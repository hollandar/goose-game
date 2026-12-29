// M5-T11 sample game (the M5 exit criterion): the small playable level
// grown from the M5-T9 API-shape skeleton — everything a game touches,
// in the frozen form, doing something:
//
//   * a first-person character over the physics stack (the
//     CharacterVirtual controller behind camera::fp_bind_physics —
//     gravity, jumping, the camera riding the feet),
//   * three collectible pickups — game components (a Store<Pickup>,
//     ADR-07's data-driven pattern) collected by proximity; each
//     collection deletes its entity, and the EV_ENTITY_DESTROYED the
//     bus emits is what scores (R-LOOP-3: the bus is the record, the
//     game reacts on its own drain),
//   * a hinge-seesaw puzzle prop: a plank hinged mid-air over a
//     fulcrum, a marble resting on its raised end — walk into the
//     marble (the game-side kick policy, 04_physics' shove pattern)
//     and it rolls, rocking the plank as its weight crosses the hinge,
//   * an action-driven flashlight: a point-light entity riding the
//     camera, toggled by the `flashlight` action (F),
//   * a win state: collect all three and the run prints its win line,
//   * the saved-scene + bindings-file workflow (R-EXT-4 / ADR-08):
//     the level is built, saved to examples/05_game/level.scene, then
//     cleared and reloaded from those bytes before physics attaches —
//     the in-process world-reload path, exercised for real; the
//     bindings load from the user's config dir when present, else the
//     bundled examples/05_game/bindings.json; R resets the world
//     through the same save-bytes path mid-play.
//
// The CI determinism gate (the test criterion — "600 frames, zero
// asserts, deterministic seed scenario hash"): the headless run is a
// scripted director's playthrough — settle, collect the two floor
// orbs, jump-collect the pedestal orb (win), then kick the marble off
// the seesaw and settle — hashing the state at frame 600 (the plank
// and marble transforms, the character's feet, the score, the
// flashlight bit; FNV-1a over little-endian bytes, 04_physics'
// pattern). Jolt's determinism contract (same binary + same API call
// order) plus the pinned detmath transcendentals on the sim path
// (ADR-13, M8-T1) make the hash host-independent by construction;
// CI compares it against examples/05_game/golden_hash.txt and
// structurally verifies the golden frame (tools/verify_sample_golden).
//
// Frame-rate note (the honest limit): headless frames spin free
// (sub-millisecond), so the engine's wall-clock fixed-step accumulator
// reports 0 steps there — the headless path steps physics exactly once
// per frame (deterministic 60 Hz sim, 04_physics' pattern). Windowed,
// the engine's accumulator drives the step count (real-time correct at
// any refresh rate; pause freezes it, slow-mo stretches it).
//
// Run from the repo root:
//   goose run examples/05_game/game.goose
// Controls: WASD/arrows move · mouse look (click to capture, Esc
// release) · Space jump · F flashlight · P pause · LeftAlt slow-mo
// (the bundled bindings.json's rebinding of the default LeftShift) ·
// R reset the world through the saved level bytes.
import engine from "../..";
import engine.scene;
import engine.input;
import engine.render;
import engine.assets;
import engine.anim;    // the skeleton/clip/playback API (M6-T15's Animation panel)
import engine.physics;
import engine.camera;
import engine.detmath; // pinned atan2 — the hash path (ADR-13, M8-T1)
import engine.imgui;
import engine.editor;
import engine.profiler; // the CPU timers + history rings (M6-T11)
import engine.geometry; // aabb_transform — the pick table's world bounds
import quat;   // compose — the per-body world matrices
import vec;    // vec3<f64> / vec4<f64>
import mat;    // mul — the view-projection for the light cull
import binary; // write_f64le — the byte-exact state hash
import math;   // sqrt
import os;     // write_file / read_file / file_exists — the level + bindings files

// --- constants ------------------------------------------------------------------

// The headless cap: the hash fires at HASH_FRAME (600 sim steps in);
// iteration 600 exists to save the golden one frame late (save_golden's
// note — iteration 599's submitted frame IS the hash state).
const FRAME_CAP:  u64 = 601;
const HASH_FRAME: i64 = 600;
const TIMEOUT:    i64 = 1000000000;

const FIXED_DT:         f64   = 1.0 / 60.0; // the headless sim step (04_physics')
const SLOW_SCALE:       f64   = 0.25;       // the slow-mo hook's scale
const GAME_NAME:        u8[:] = "05_game"; // the bindings.json identity
const LEVEL_PATH:       u8[:] = "examples/05_game/level.scene";
const BINDINGS_BUNDLED: u8[:] = "examples/05_game/bindings.json";

// The raw-scan GLFW codes (04_physics' direct-wiring pattern — the
// ACTION layer owns the real mapping; these are the capture/reset
// keys only).
const MOUSE_LEFT:   i32 = 0;

// The level's geometry (the floor's top face is y = 0; 16x16 slab):
const SPAWN:      vec3<f64> = vec3<f64> { 0.0, 0.0, 5.0 }; // the feet
const EYE:        f64       = 1.6;                         // the camera offset
const FLOOR_POS:  vec3<f64> = vec3<f64> { 0.0, -0.25, 0.0 };
const FLOOR_HALF: vec3<f64> = vec3<f64> { 8.0, 0.25, 8.0 };
const WALLN_POS:  vec3<f64> = vec3<f64> { 0.0, 1.0, -7.75 };
const WALLN_HALF: vec3<f64> = vec3<f64> { 8.0, 1.0, 0.25 };
const WALLW_POS:  vec3<f64> = vec3<f64> { -7.75, 1.0, 0.0 };
const WALLW_HALF: vec3<f64> = vec3<f64> { 0.25, 1.0, 8.0 };
const PED_POS:    vec3<f64> = vec3<f64> { 2.5, 0.5, -3.5 };
const PED_HALF:   vec3<f64> = vec3<f64> { 0.35, 0.5, 0.35 };

// The pickups (static entities — sensors, not bodies; the collection
// is a distance check against the character's feet).
const ORB1_POS:    vec3<f64> = vec3<f64> { 1.2, 0.35, 3.8 };
const ORB2_POS:    vec3<f64> = vec3<f64> { -3.5, 0.35, 2.0 };
const ORB3_POS:    vec3<f64> = vec3<f64> { 2.5, 1.18, -3.5 }; // on the pedestal
const PICK_RADIUS: f64       = 1.0; // the collection radius (feet -> orb)

// The seesaw: a plank hinged at its centre over a fulcrum post, a
// stopper holding its west end level under the marble's weight. The
// marble rests on the west end; kicked east it rolls across the hinge
// and the plank rocks after it (the puzzle prop).
const POST_POS:     vec3<f64> = vec3<f64> { -3.0, 0.35, -3.0 };
const POST_HALF:    vec3<f64> = vec3<f64> { 0.15, 0.35, 0.15 };
const STOPPER_POS:  vec3<f64> = vec3<f64> { -4.3, 0.36, -3.0 };
const STOPPER_HALF: vec3<f64> = vec3<f64> { 0.10, 0.36, 0.15 };
const PLANK_POS:    vec3<f64> = vec3<f64> { -3.0, 0.80, -3.0 };
const PLANK_HALF:   vec3<f64> = vec3<f64> { 1.5, 0.07, 0.2 };
const HINGE_PT:     vec3<f64> = vec3<f64> { -3.0, 0.80, -3.0 }; // the plank's centre
const HINGE_AXIS:   vec3<f64> = vec3<f64> { 0.0, 0.0, 1.0 };    // rocks in the X-Y plane
const MARBLE_POS:   vec3<f64> = vec3<f64> { -4.3, 1.05, -3.0 }; // plank top + radius
const MARBLE_R:     f64       = 0.18;

// The kick policy (04_physics' shove, generalised to the marble):
// CharacterVirtual collides with dynamic bodies as an obstacle but
// never pushes them — the game-side impulse is the interaction.
const KICK_REACH: f64 = 1.15; // xz reach (char radius + marble + margin)
const KICK_VN:    f64 = 0.4;  // the approach-speed gate (m/s)
const KICK_IMP:   f64 = 3.0;  // the impulse cap (N*s; marble mass 1.5)

// The lights: a warm directional sun + the camera-riding flashlight.
const SUN_DIR:      vec3<f64> = vec3<f64> { 0.35, 0.8, 0.45 };
const SUN_INT:      f64       = 1.8;
const FLASH_COLOR:  vec3<f64> = vec3<f64> { 1.0, 0.88, 0.7 };
const FLASH_INT:    f64       = 3.5;
const FLASH_RANGE:  f64       = 9.0;
const LIGHT_BUDGET: i64       = 8; // light_list_build's permutation size

// M6-T8: the material preview chain's pixel size (square — the
// Materials panel displays it at native size or smaller).
const MAT_PREVIEW_PX: i32 = 256;

// M6-T15: the animation preview's square mini-viewport + the demo
// rig (char.glb — the Walk/Idle clips on a skinned quad, 03_anim's
// fixture). The editor branch loads it; the non-editor path never
// touches it (the CI goldens run that path — byte-identical).
const ANIM_PREVIEW_PX: i32         = 256;
const CHAR_GLB:        const u8[:] =
    embed_file("../../test/fixtures/gltf/char.glb");

// --- the hash + hex helpers (04_physics') ----------------------------------------

fn mat4_f32(m: vec4<f64>[4]) -> f32[16] {
    return [m[0].x as f32, m[0].y as f32, m[0].z as f32, m[0].w as f32,
            m[1].x as f32, m[1].y as f32, m[1].z as f32, m[1].w as f32,
            m[2].x as f32, m[2].y as f32, m[2].z as f32, m[2].w as f32,
            m[3].x as f32, m[3].y as f32, m[3].z as f32, m[3].w as f32];
}

/// FNV-1a 64 over bytes: the state hash's mixer.
/// Example:
///     let h = fnv1a(buf);
fn fnv1a(data: const u8[:]) -> u64 {
    var h: u64 = 0xcbf29ce484222325;
    for i in 0..data.len {
        h = h ^ data[i];
        h = h * 1099511628211;
    }
    return h;
}

/// One hex digit of a nibble ('0'..'f').
fn hex_digit(n: u64) -> u8 {
    if n < 10 { return 48 + n as u8; }
    return 87 + n as u8;
}

/// A u64 as 16 lowercase hex characters (the hash's print shape).
/// Example:
///     print("SAMPLE_HASH ", hex16(state_hash(world, plank, marble, ch, score, flash)));
fn hex16(v: u64) -> u8[>..] {
    var out: u8[>..] = [];
    var i:   i64     = 15;
    while i >= 0 {
        let sh = (i * 4) as u64;
        out.push(hex_digit((v >> sh) & 15));
        i -= 1;
    }
    return out;
}

/// The state hash: the plank's + marble's synced Transforms (the
/// seesaw's state — what the hinge did) + the character's feet + the
/// score + the flashlight bit, FNV-1a over little-endian bytes. Call
/// AFTER physics::tick (the Transforms are the render poses — what the
/// draw shows is what the hash counts). Byte-exact, so the same sim
/// state always hashes the same on this platform class.
/// Example:
///     let h = state_hash(world, s.plank, s.marble, ch, score, flash_on);
fn state_hash(world: u64, plank: u32, marble: u32, ch: u64,
              score: i64, flash: bool) -> u64 {
    var buf: u8[>..] = [];
    let dyn: u32[2] = [plank, marble];
    var i: i64 = 0;
    while i < 2 {
        let t, ok = scene::transform_get(dyn[i]);
        if ok {
            binary::write_f64le(buf, t.pos.x);
            binary::write_f64le(buf, t.pos.y);
            binary::write_f64le(buf, t.pos.z);
            binary::write_f64le(buf, t.rot.x);
            binary::write_f64le(buf, t.rot.y);
            binary::write_f64le(buf, t.rot.z);
            binary::write_f64le(buf, t.rot.w);
        }
        i += 1;
    }
    let feet = physics::character_get_position(world, ch);
    binary::write_f64le(buf, feet.x);
    binary::write_f64le(buf, feet.y);
    binary::write_f64le(buf, feet.z);
    buf.push(score as u8);
    buf.push(if flash { 1 } else { 0 });
    return fnv1a(buf);
}

/// A flat-color material block (the 194/03_anim 16-float layout): the
/// albedo AND the emissive carry the color (zero lights would show the
/// emissive exactly; under the sun + flashlight the albedo is what the
/// lights shade — the hue is the family's identity either way).
/// Example:
///     let m = mat_color(0.42, 0.44, 0.48);
fn mat_color(r: f64, g: f64, b: f64) -> f32[16] {
    return [r as f32, g as f32, b as f32, 1.0,
            0.0, 1.0,
            0.0, 0.0,
            r as f32, g as f32, b as f32, 0.0,
            1.0, 1.0, 0.0, 0.0];
}

/// The 1x1x1 cube centered at the origin: 24 verts, flat per-face
/// normals, tangent +x, zero UVs (04_physics' — every body draws it
/// scaled by its full extents through the world push constant).
fn cube_verts() -> f32[>..] {
    var out: f32[>..] = [];
    out.resize(24 * assets::MESH_VERTEX_FLOATS, 0.0);
    let nrm: f64[18] = [
        1.0, 0.0, 0.0, -1.0, 0.0, 0.0,
        0.0, 1.0, 0.0, 0.0, -1.0, 0.0,
        0.0, 0.0, 1.0, 0.0, 0.0, -1.0,
    ];
    let cor: f64[72] = [
        0.5, -0.5, -0.5, 0.5, 0.5, -0.5, 0.5, 0.5, 0.5, 0.5, -0.5, 0.5,
        -0.5, -0.5, -0.5, -0.5, -0.5, 0.5, -0.5, 0.5, 0.5, -0.5, 0.5, -0.5,
        -0.5, 0.5, -0.5, -0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5, -0.5,
        -0.5, -0.5, -0.5, 0.5, -0.5, -0.5, 0.5, -0.5, 0.5, -0.5, -0.5, 0.5,
        -0.5, -0.5, 0.5, 0.5, -0.5, 0.5, 0.5, 0.5, 0.5, -0.5, 0.5, 0.5,
        -0.5, -0.5, -0.5, -0.5, 0.5, -0.5, 0.5, 0.5, -0.5, 0.5, -0.5, -0.5,
    ];
    var f: i64 = 0;
    while f < 6 {
        var v: i64 = 0;
        while v < 4 {
            let o = (f * 4 + v) * assets::MESH_VERTEX_FLOATS;
            out[o] = cor[f * 12 + v * 3] as f32;
            out[o + 1] = cor[f * 12 + v * 3 + 1] as f32;
            out[o + 2] = cor[f * 12 + v * 3 + 2] as f32;
            out[o + 3] = nrm[f * 3] as f32;
            out[o + 4] = nrm[f * 3 + 1] as f32;
            out[o + 5] = nrm[f * 3 + 2] as f32;
            out[o + 6] = 1.0; out[o + 7] = 0.0; out[o + 8] = 0.0; out[o + 9] = 1.0;
            v += 1;
        }
        f += 1;
    }
    return out;
}

// --- the level --------------------------------------------------------------------

/// A game component (ADR-07's pattern): the pickup marker. The Store
/// is the component storage; the entities are plain scene entities
/// (Transform only — sensors, not bodies).
struct Pickup {
    value:     i32  = 10,
    collected: bool = false,
}

/// The level's entities (build order = the attach order for physics).
/// The handles survive the save/clear/load cycle (the scene format
/// carries slot + generation), so the game keeps this struct across
/// the reload and re-seeds the Store on the other side.
struct Level {
    floor:   u32 = 0,
    wall_n:  u32 = 0,
    wall_w:  u32 = 0,
    ped:     u32 = 0,
    post:    u32 = 0,
    stopper: u32 = 0,
    plank:   u32 = 0,
    marble:  u32 = 0,
    orb1:    u32 = 0,
    orb2:    u32 = 0,
    orb3:    u32 = 0,
    sun:     u32 = 0,
    flash:   u32 = 0,
    count:   i64 = 0,
}

/// The physics handles the game needs after the attach: the character
/// (the camera rides it; the hash counts its feet) and the marble's
/// Jolt body (the kick's impulse API takes handles).
struct PhysHandles {
    ch:       u64 = 0,
    marble_h: u64 = 0,
}

/// One entity + a RigidBody component + a Transform: the box-body
/// builder (04_physics' add_body — the component carries the shape,
/// body_add reads it back, so the save/load cycle re-attaches cleanly).
/// Example:
///     let e = add_box(world, FLOOR_POS, FLOOR_HALF, scene::MOTION_STATIC, -1.0, -1.0);
fn add_box(pos: vec3<f64>, half: vec3<f64>, motion: i32,
           mass: f64, friction: f64) -> u32 {
    let e = scene::entity_new();
    if e == scene::ENTITY_NONE {
        print("FATAL: entity_new failed"); exit(1);
    }
    var t = scene::Transform { .. };
    t.pos = pos;
    scene::transform_set(e, t);
    var rb = scene::RigidBody { .. };
    rb.shape = scene::SHAPE_BOX;
    rb.dims = half;
    rb.motion = motion;
    rb.mass = mass;
    rb.friction = friction;
    if scene::rigid_body_set(e, rb) != 0 {
        print("FATAL: rigid_body_set failed"); exit(1);
    }
    return e;
}

/// Build the level's SCENE side only — entities, Transforms,
/// RigidBody components, Light components. No physics yet: the
/// save/clear/load cycle (below) re-attaches the bodies from the
/// reloaded components, which is the R-EXT-4 world-reload path
/// (ADR-08) exercised for real. Exits on a failed entity_new (the
/// honest failure; the level's ~13 entities cannot hit the arena cap).
fn build_level() -> Level {
    scene::clear();
    var l = Level { .. };
    l.floor = add_box(FLOOR_POS, FLOOR_HALF, scene::MOTION_STATIC, -1.0, -1.0);
    l.wall_n = add_box(WALLN_POS, WALLN_HALF, scene::MOTION_STATIC, -1.0, -1.0);
    l.wall_w = add_box(WALLW_POS, WALLW_HALF, scene::MOTION_STATIC, -1.0, -1.0);
    l.ped = add_box(PED_POS, PED_HALF, scene::MOTION_STATIC, -1.0, -1.0);
    l.post = add_box(POST_POS, POST_HALF, scene::MOTION_STATIC, -1.0, -1.0);
    l.stopper = add_box(STOPPER_POS, STOPPER_HALF, scene::MOTION_STATIC, -1.0, -1.0);
    // The seesaw's dynamic half: the plank (hinged below) and the
    // marble (a sphere — dims.x is the radius for SHAPE_SPHERE).
    l.plank = add_box(PLANK_POS, PLANK_HALF, scene::MOTION_DYNAMIC, 8.0, -1.0);
    l.marble = scene::entity_new();
    if l.marble == scene::ENTITY_NONE {
        print("FATAL: entity_new failed"); exit(1);
    }
    var mt = scene::Transform { .. };
    mt.pos = MARBLE_POS;
    scene::transform_set(l.marble, mt);
    var mrb = scene::RigidBody { .. };
    mrb.shape = scene::SHAPE_SPHERE;
    mrb.dims = vec3<f64> { MARBLE_R, 0.0, 0.0 };
    mrb.motion = scene::MOTION_DYNAMIC;
    mrb.mass = 1.5;
    mrb.friction = 0.45;
    if scene::rigid_body_set(l.marble, mrb) != 0 {
        print("FATAL: rigid_body_set failed"); exit(1);
    }
    // The pickups: plain Transform entities (the Store<Pickup> side is
    // the game's; seeded after the load — below).
    l.orb1 = scene::entity_new();
    l.orb2 = scene::entity_new();
    l.orb3 = scene::entity_new();
    if l.orb1 == scene::ENTITY_NONE || l.orb2 == scene::ENTITY_NONE
            || l.orb3 == scene::ENTITY_NONE {
        print("FATAL: entity_new failed"); exit(1);
    }
    var ot = scene::Transform { .. };
    ot.pos = ORB1_POS; scene::transform_set(l.orb1, ot);
    ot.pos = ORB2_POS; scene::transform_set(l.orb2, ot);
    ot.pos = ORB3_POS; scene::transform_set(l.orb3, ot);
    // The lights: the sun (directional — its Transform's position IS
    // the shine direction, 02_lit's convention) and the flashlight
    // (the point light; the game rides it on the camera every frame).
    l.sun = scene::entity_new();
    l.flash = scene::entity_new();
    if l.sun == scene::ENTITY_NONE || l.flash == scene::ENTITY_NONE {
        print("FATAL: entity_new failed"); exit(1);
    }
    var st = scene::Transform { .. };
    st.pos = normalize(SUN_DIR);
    scene::transform_set(l.sun, st);
    var lt_sun = scene::Light { .. };
    lt_sun.kind = scene::LIGHT_DIRECTIONAL;
    lt_sun.color = vec3<f64> { 1.0, 0.97, 0.9 };
    lt_sun.intensity = SUN_INT;
    if scene::light_set(l.sun, lt_sun) != 0 {
        print("FATAL: light_set failed"); exit(1);
    }
    var ft = scene::Transform { .. };
    ft.pos = SPAWN + vec3<f64> { 0.0, EYE, 0.0 };
    scene::transform_set(l.flash, ft);
    var lt_flash = scene::Light { .. };
    lt_flash.kind = scene::LIGHT_POINT;
    lt_flash.color = FLASH_COLOR;
    lt_flash.intensity = FLASH_INT;
    lt_flash.range = FLASH_RANGE;
    if scene::light_set(l.flash, lt_flash) != 0 {
        print("FATAL: light_set failed"); exit(1);
    }
    l.count = scene::entity_count();
    return l;
}

/// Attach the physics: a body per RigidBody component (body_add reads
/// the component back — the reloaded level re-attaches identically),
/// the plank's hinge, the character. Exits on a refused body/hinge/
/// character (the CI gate must not pass on a dead world).
/// Example:
///     let ph = attach_physics(world, l);
fn attach_physics(world: u64, l: const Level&) -> PhysHandles {
    var ph = PhysHandles { .. };
    let bodies: u32[8] = [l.floor, l.wall_n, l.wall_w, l.ped,
                          l.post, l.stopper, l.plank, l.marble];
    var i: i64 = 0;
    while i < 8 {
        let h = physics::body_add(world, bodies[i]);
        if h == 0 {
            print("FATAL: body_add refused entity ", bodies[i]);
            engine::shutdown();
            exit(1);
        }
        if bodies[i] == l.marble { ph.marble_h = h; }
        i += 1;
    }
    let hinge = physics::constraint_add_hinge(world, l.post, l.plank,
                                              HINGE_PT, HINGE_AXIS);
    if hinge == 0 {
        print("FATAL: constraint_add_hinge refused");
        engine::shutdown();
        exit(1);
    }
    ph.ch = physics::character_create(world, SPAWN,
                 quat<f64> { 0.0, 0.0, 0.0, 1.0 },
                 physics::CharacterParams { radius: 0.4, half_height: 0.6 });
    if ph.ch == 0 {
        print("FATAL: character_create refused");
        engine::shutdown();
        exit(1);
    }
    return ph;
}

// --- the scripted director (the CI determinism) ------------------------------------

/// One frame of scripted input + view override — the director's output
/// (04_physics' ScriptOut shape).
struct ScriptOut {
    forward: f64  = 0.0,
    right:   f64  = 0.0,
    jump:    bool = false,
    yaw:     f64  = 0.0,
}

/// The director's state: the phase machine (settle -> orb1 -> orb2 ->
/// pedestal jump -> seesaw kick -> settle), its own settle clock (an
/// R-reset re-runs the phases even at frame > 60), the jump edge and
/// the kicked flag.
struct Director {
    phase:    i32  = 0,
    settle:   i64  = 0,
    jumped:   bool = false,
    kicked:   bool = false,
    ped_wait: i64  = 0,
}

/// Steer toward a world xz target: the yaw that faces it + full
/// forward. forward_flat(yaw) = (-sin yaw, 0, -cos yaw), so the yaw
/// facing (dx, dz) is atan2(-dx, -dz). Returns the xz distance.
fn home(s: ScriptOut&, feet: vec3<f64>, tx: f64, tz: f64) -> f64 {
    let dx = tx - feet.x;
    let dz = tz - feet.z;
    let d = sqrt(dx * dx + dz * dz);
    if d > 1.0e-6 { s.yaw = detmath::atan2(-dx, -dz); }
    s.forward = 1.0;
    return d;
}

/// The playthrough script: homing waypoints (self-tuning — the level
/// geometry can move and the director adapts), one jump edge at the
/// pedestal, the seesaw kick from the marble's west side, then settle.
/// The camera's yaw/pitch are set directly (the script never captures
/// the cursor — mouse-look is the player's). `got3` is the win state
/// (the phase machine advances on it); `marble` is the live marble
/// position (the kick phase homes onto it).
/// Example:
///     let s = dir_step(&d, feet, marble_pos, won);
fn dir_step(d: Director&, feet: vec3<f64>,
            marble: vec3<f64>, got3: bool) -> ScriptOut {
    var s = ScriptOut { .. };
    if d.phase == 0 {
        d.settle = d.settle + 1;
        if d.settle >= 60 { d.phase = 1; }
        return s; // settle: the marble + plank find rest
    }
    if d.phase == 1 {
        if home(s, feet, ORB1_POS.x, ORB1_POS.z) < 0.5 { d.phase = 2; }
        return s;
    }
    if d.phase == 2 {
        if home(s, feet, ORB2_POS.x, ORB2_POS.z) < 0.5 { d.phase = 3; }
        return s;
    }
    if d.phase == 3 {
        // The pedestal — three beats, because the engine's jump policy
        // is strict: character_move fires the jump edge only from
        // GROUND_ON_GROUND, and a capsule pressed against a wall reads
        // ON_STEEP (Jolt), where the edge is refused and vel.y is
        // overwritten (the wall-slide). So: (a) approach with the
        // capsule CLEAR of the pedestal (contact starts at ~0.9 m at
        // the corner); at ~1.08 m fire the jump edge with ZERO
        // horizontal input — a vertical hop off open floor; (b) rise
        // straight up (apex ~1.28 m clears the 1.0 m top); (c) once
        // the feet pass ~1.05 m, resume homing — the descent drifts
        // over the pedestal and collects ORB3 at its height. ped_wait
        // re-arms the edge if a jump ever gets refused (safety).
        let dx = PED_POS.x - feet.x;
        let dz = PED_POS.z - feet.z;
        let dd = sqrt(dx * dx + dz * dz);
        if dd > 1.0e-6 { s.yaw = detmath::atan2(-dx, -dz); } // face the pedestal
        if !d.jumped {
            s.forward = 1.0;
            if dd < 1.08 {
                s.jump = true;
                s.forward = 0.0; // the jump frame: no horizontal input
                d.jumped = true;
            }
        } else if feet.y > 1.05 {
            s.forward = 1.0; // drift over the top on the way down
        } else {
            d.ped_wait = d.ped_wait + 1;
            if d.ped_wait > 90 { d.jumped = false; d.ped_wait = 0; }
        }
        if got3 { d.phase = 4; d.jumped = false; d.ped_wait = 0; }
        return s;
    }
    if d.phase == 4 && !d.kicked {
        // The seesaw: the plank's z band is [-3.2, -2.8] with its
        // underside at 0.73 — the capsule (taller) cannot pass through.
        // Route SOUTH to z=-1.0 (clear of the band) and WEST to x=-5.4
        // (clear of the stopper at -4.3 and the plank's west end at
        // -4.5) — one waypoint serves both legs (the straight path
        // from the pedestal area crosses the plank's z band east of
        // the plank). Then north into the marble's row and in from the
        // WEST — the kick pushes the marble ALONG the plank, not off
        // its side. The kicked flag waits for a real displacement
        // (0.8 m): the character's chase keeps the kick topped up
        // while the marble crosses the hinge, and the plank rocks.
        if feet.x > -4.9 {
            home(s, feet, -5.4, -1.0);
        } else {
            let kx = MARBLE_POS.x - 0.9; // due west of the marble
            let d1 = home(s, feet, kx, MARBLE_POS.z);
            if d1 < 0.25 {
                home(s, feet, marble.x, marble.z); // step in: kick fires
            }
            let mdx = marble.x - MARBLE_POS.x;
            let mdz = marble.z - MARBLE_POS.z;
            if mdx * mdx + mdz * mdz > 0.64 {
                d.kicked = true; // the marble moved: the kick landed
                d.phase = 5;
            }
        }
        return s;
    }
    // Phase 5 (post-kick): settle — face the seesaw (the payoff view:
    // the plank rocks, the marble rolls away east). No movement: the
    // wish is zero whatever the yaw, so the feet (and the hash) don't
    // care which way the camera looks.
    let dx = PLANK_POS.x - feet.x;
    let dz = PLANK_POS.z - feet.z;
    if dx * dx + dz * dz > 1.0e-6 { s.yaw = detmath::atan2(-dx, -dz); }
    return s;
}

// --- the game-side interactions ----------------------------------------------------

/// The marble's kick (04_physics' push_box_step, generalised): while
/// the character is on the marble's WEST side and moving toward it, an
/// impulse toes the marble EAST — the puzzle's intended shove (the
/// marble rolls ALONG the plank toward the hinge and rocks it, never
/// off its side). Half-correction per step toward the approach speed
/// (capped). The character's velocity comes from the controller; the
/// marble's from the synced position delta (the shim has no
/// body-velocity getter; the delta is the solver's own bits). A pure
/// function of the synced state — the scripted CI run stays
/// bit-deterministic.
/// Example:
///     kick_marble(world, ph.ch, l.marble, ph.marble_h, feet, prev_marble);
fn kick_marble(world: u64, ch: u64, marble_e: u32, marble_h: u64,
               feet: vec3<f64>, prev: vec3<f64>) -> vec3<f64> {
    let t, ok = scene::transform_get(marble_e);
    if !ok { return prev; }
    let mp = t.pos;
    let dx = mp.x - feet.x;
    let dz = mp.z - feet.z;
    let dist2 = dx * dx + dz * dz;
    if dist2 > KICK_REACH * KICK_REACH || dist2 < 1.0e-8 { return mp; }
    // The west-side gate: the shove is EAST, so the character has to
    // be on the marble's west side (dx > 0.1) — a kick from any other
    // side does nothing (walk around).
    if dx < 0.1 { return mp; }
    let cv = physics::character_get_velocity(world, ch);
    let dist = sqrt(dist2);
    let ux = dx / dist;
    let uz = dz / dist;
    let vn = cv.x * ux + cv.z * uz; // the approach speed
    if vn < KICK_VN { return mp; }
    let mx = (mp.x - prev.x) / FIXED_DT; // the marble's eastward speed
    var target = vn * 0.7;
    if target > 2.5 { target = 2.5; }
    if mx >= target { return mp; }
    var icap = 1.5 * (target - mx) * 0.5; // the marble's mass
    if icap > KICK_IMP { icap = KICK_IMP; }
    physics::body_apply_impulse(world, marble_h,
                                vec3<f64> { icap, 0.0, 0.0 });
    return mp;
}

// --- input setup (the skeleton's shape, grown) --------------------------------------

/// Define the actions, bind their defaults, load the bindings file.
/// Returns the action count; exits on a setup failure that a fresh
/// reset() cannot cause (the honest error-propagation shape).
/// The bindings: the user's rebinds (bindings_path — $XDG_CONFIG_HOME
/// or $HOME/.config) win when present; else the game's BUNDLED
/// bindings.json loads (the file-replaces-the-active-set semantics,
/// M5-T5 — the bundled file is complete, so nothing is lost). A
/// missing file everywhere is a no-op (the defaults stand).
fn setup_input() -> i64 {
    input::reset();

    // The gameplay actions (the `game` context gates them — a menu
    // pushing its own context silences them for free).
    let fwd = input::action_define("move_forward", false);
    let back = input::action_define("move_back", false);
    let left = input::action_define("move_left", false);
    let right = input::action_define("move_right", false);
    let jump = input::action_define("jump", false);
    let flash = input::action_define("flashlight", false);
    if fwd == 0 || back == 0 || left == 0 || right == 0
            || jump == 0 || flash == 0 {
        print("FATAL: action_define failed"); exit(1);
    }
    var bad = false;
    if input::bind_default(fwd, input::SRC_KEY, input::KEY_W, 0) != 0
            || input::bind_default(fwd, input::SRC_KEY, input::KEY_UP, 0) != 0
            || input::bind_default(back, input::SRC_KEY, input::KEY_S, 0) != 0
            || input::bind_default(back, input::SRC_KEY, input::KEY_DOWN, 0)
                != 0
            || input::bind_default(left, input::SRC_KEY, input::KEY_A, 0)
                != 0
            || input::bind_default(left, input::SRC_KEY, input::KEY_LEFT, 0)
                != 0
            || input::bind_default(right, input::SRC_KEY, input::KEY_D, 0)
                != 0
            || input::bind_default(right, input::SRC_KEY, input::KEY_RIGHT, 0)
                != 0
            || input::bind_default(jump, input::SRC_KEY, input::KEY_SPACE, 0)
                != 0
            || input::bind_default(flash, input::SRC_KEY, input::KEY_F, 0)
                != 0 {
        bad = true;
    }
    if bad { print("FATAL: bind_default failed"); exit(1); }

    // Contexts: the gameplay actions live in `game`; pause and the
    // slow-mo hook stay context-free (raw visibility).
    var c: i64 = 0;
    while c < 6 {
        let a = if c == 0 { fwd } else if c == 1 { back }
                else if c == 2 { left } else if c == 3 { right }
                else if c == 4 { jump } else { flash };
        if input::action_add_context(a, "game") != 0 {
            print("FATAL: action_add_context failed"); exit(1);
        }
        c += 1;
    }
    let pause = input::action_define("pause", false);
    let slow = input::action_define("slowmo", false);
    if pause == 0 || slow == 0
            || input::bind_default(pause, input::SRC_KEY, input::KEY_P, 0)
                != 0
            || input::bind_default(slow, input::SRC_KEY,
                                   input::KEY_LEFT_SHIFT, 0) != 0 {
                print("FATAL: pause/slowmo setup failed"); exit(1);
            }

    // The bindings file: the user's rebinds when present, else the
    // bundled one (the demo's "uses the bindings file" path).
    let user = input::bindings_path(GAME_NAME);
    var path = user;
    var from_user = true;
    if user.len == 0 || !file_exists(user) {
        path = BINDINGS_BUNDLED;
        from_user = false;
    }
    let r = input::load_bindings(path);
    if r < 0 {
        print("note: bindings not loaded (", r, ") — running on defaults");
    } else {
        print("bindings: ", path, if from_user { " (user)" } else { " (bundled)" });
    }
    return input::action_count();
}

// --- the golden save (04_physics') ---------------------------------------------------

/// Save one golden PPM. The engine owns the frame boundary, so the
/// capture runs ONE FRAME LATE: frame f-1 is fully submitted by
/// iteration f's start; wait_idle lands its staging copy.
fn save_golden(sc: render::Swapchain&, rb: render::Readback&,
               path: const u8[:], frame: i64) {
    if render::wait_idle(sc, TIMEOUT) != 0 {
        print("FATAL: wait_idle: ", render::last_error());
        engine::shutdown();
        exit(1);
    }
    if render::readback_save_ppm(rb, path) == 0 {
        print("golden frame ", frame, ": ", path);
    } else {
        print("FATAL: golden save: ", render::last_error());
        engine::shutdown();
        exit(1);
    }
}

/// One solid draw: the entity's synced Transform -> the unit cube
/// scaled to the body's full extents through the world push constant.
fn draw_body(sc: render::Swapchain&, p: render::Pipeline&, mesh: u64,
             e:       u32, half: vec3<f64>, mat: const f32[:],
             frame48: const f32[:], tex: const u64[:], samp: const u64[:],
             lights: const f32[:]) {
    let wt, ok = scene::world_transform_get(e);
    if !ok { return; } // deleted (collected) entities simply do not draw
    // Use the same scaled, parented transform as picking and the orbit guide.
    var w = wt.matrix;
    w[0] = w[0] * (2.0 * half.x);
    w[1] = w[1] * (2.0 * half.y);
    w[2] = w[2] * (2.0 * half.z);
    let m = mat4_f32(w);
    if render::draw_mesh(sc, p, mesh, mat, frame48, tex, samp, m,
                         lights) != 0 {
        print("FATAL: draw_mesh: ", render::last_error());
        engine::shutdown();
        exit(1);
    }
}

// --- main ----------------------------------------------------------------------------

// --- the editor's picking/selection wiring (M6-T4, R-EDIT-2) ------------------------

/// The click's hit-test result: kind 0 = none (empty space), 1 = an
/// entity, 2 = a gizmo handle (ent = the selected entity's handle).
struct EdHit {
    kind:   i32 = 0,
    ent:    u32 = 0,
    handle: i32 = -1,
    angle: f64 = 0.0,
}

// Measure handle reach and grab radius in logical display points.
const ED_HIT_PX: f64 = 16.0;
const ED_ARM_POINTS: f64 = 92.0;

fn ed_arm_size(cam: camera::Camera, center: vec3<f64>, panel_h: f64,
               density: f64) -> f64 {
    if panel_h <= 0.0 { return editor::GIZMO_SIZE; }
    var half_height = cam.ortho_size;
    if !cam.ortho {
        let depth = dot(center - cam.pos, camera::forward(cam));
        if depth <= 0.0 { return editor::GIZMO_SIZE; }
        half_height = depth * tan(radians(cam.fov_deg) * 0.5);
    }
    return 2.0 * half_height * ED_ARM_POINTS * density / panel_h;
}

/// M6-T5: the editor viewport's body draw — the hierarchy panel's
/// visibility toggle's consumer (the Editor component's visible
/// flag). Hidden entities skip their draw; the non-editor path keeps
/// calling draw_body directly, so the golden gate's frames stay
/// untouched.
fn draw_body_v(sc: render::Swapchain&, p: render::Pipeline&, mesh: u64,
             e:       u32, half: vec3<f64>, mat: const f32[:],
             frame48: const f32[:], tex: const u64[:], samp: const u64[:],
             lights: const f32[:]) {
    if !scene::editor_visible(e) { return; }
    draw_body(sc, p, mesh, e, half, mat, frame48, tex, samp, lights);
}

/// One pick-table row: entity `e` + its world AABB (the known half-
/// extents through the cascade's world matrix — the construction 70_gizmo
/// pins). A deleted/unknown entity simply does not enter the table.
fn pick_add(out: editor::PickEntry[>..]&, e: u32, half: vec3<f64>) {
    if e == scene::ENTITY_NONE { return; }
    // M6-T5: hidden entities leave the pick table — the cursor can't
    // hover or click what the viewport doesn't draw (the hierarchy
    // still lists them, dimmed, so they can be un-hidden).
    if !scene::editor_visible(e) { return; }
    let wt, ok = scene::world_transform_get(e);
    if !ok { return; }
    let ab = geometry::aabb_transform(
        geometry::aabb_from_center_extents(
            vec3<f64> { 0.0, 0.0, 0.0 }, half),
        wt.matrix);
    out.push(editor::PickEntry { entity: e, aabb: ab });
}

fn body_half(l: const Level&, e: u32) -> vec3<f64> {
    if e == l.floor { return FLOOR_HALF; }
    if e == l.wall_n { return WALLN_HALF; }
    if e == l.wall_w { return WALLW_HALF; }
    if e == l.ped { return PED_HALF; }
    if e == l.post { return POST_HALF; }
    if e == l.stopper { return STOPPER_HALF; }
    if e == l.plank { return PLANK_HALF; }
    if e == l.marble { return vec3<f64> { MARBLE_R, MARBLE_R, MARBLE_R }; }
    return vec3<f64> { 0.13, 0.13, 0.13 };
}

/// The pick table: the level's entities + their known half-extents ->
/// world AABBs. Rebuilt per frame in the draw branch (the dynamic
/// entities move).
/// Example:
///     var entries = build_pick_table(lvl);
fn build_pick_table(l: const Level&) -> editor::PickEntry[>..] {
    var out: editor::PickEntry[>..] = [];
    for e in [l.floor, l.wall_n, l.wall_w, l.ped, l.post, l.stopper,
              l.plank, l.marble, l.orb1, l.orb2, l.orb3] {
        pick_add(out, e, body_half(l, e));
    }
    return out;
}

/// Entity `e`'s world AABB from the table (found flag).
fn pick_aabb(entries: editor::PickEntry[>..]&, e: u32)
        -> geometry::AABB, bool {
    var i: i64 = 0;
    while i < entries.len {
        if entries[i].entity == e {
            return entries[i].aabb, true;
        }
        i += 1;
    }
    let z = vec3<f64> { 0.0, 0.0, 0.0 };
    return geometry::aabb_new(z, z), false;
}

/// The editor's click hit-test (M6-T4): the nearest gizmo handle within
/// ED_HIT_PX of the cursor (the selected entity's, in the mode's drawn
/// set), else the entity under the cursor, else none. Every input is the
/// PREVIOUS frame's (the camera, the viewport rect, the pick table —
/// events run before the frame's viewport_update; the rect/camera only
/// move on input, so the one-frame lag is invisible). Pixels are
/// render-space: the cursor's window position scaled through the
/// viewport panel's rect onto the swapchain-sized image.
/// Example:
///     let hit = ed_hit_test(vpcam, cam, shell, pick_entries, sel,
///                           sw as f64, sh as f64, cur_x, cur_y, density);
fn ed_hit_test(vpcam: editor::Viewport, cam: camera::Camera,
               shell: editor::Shell&, entries: editor::PickEntry[>..]&,
               sel:   editor::Selection&, sw: f64, sh: f64,
               mx: f64, my: f64, density: f64) -> EdHit {
    var hit = EdHit { .. };
    if shell.vp_w <= 0.0 || shell.vp_h <= 0.0 { return hit; }
    let px = mx - shell.vp_x;
    let py = my - shell.vp_y;
    if px < 0.0 || py < 0.0 || px >= shell.vp_w
            || py >= shell.vp_h {
        return hit; // the cursor is off the viewport image
    }
    let vx = px * (sw / shell.vp_w);
    let vy = py * (sh / shell.vp_h);
    let ecam = if vpcam.use_scene_cam { cam } else { vpcam.cam };
    let view = camera::view(ecam);
    let proj = camera::projection(ecam, sw / sh);
    let vpm = mul(proj, view);
    // The handles first (the gizmo draws over the scene): the selected
    // entity's, in the mode's drawn set, nearest within the threshold.
    if sel.entity != scene::ENTITY_NONE {
        let ab, aok = pick_aabb(entries, sel.entity);
        if aok {
            let center = geometry::aabb_center(ab);
            let arm = ed_arm_size(ecam, center, shell.vp_h, density);
            var best_d = ED_HIT_PX * density;
            var h: i32 = 0;
            while h <= editor::GIZMO_HANDLE_CENTER {
                if sel.mode == editor::GIZMO_ROTATE {
                    if h > editor::GIZMO_HANDLE_Z || shell.handle_mode != sel.mode
                            || shell.handle_scale <= 0.0 { break; }
                    let dist, angle = editor::orbit_nearest(shell, h, px, py);
                    if dist < best_d && dist < 9.0 * density {
                        best_d = dist;
                        hit.kind = 2;
                        hit.ent = sel.entity;
                        hit.handle = h;
                        hit.angle = angle;
                    }
                    h += 1;
                    continue;
                }
                var drawn = false;
                if sel.mode == editor::GIZMO_SCALE {
                    drawn = h <= editor::GIZMO_HANDLE_Z
                         || h == editor::GIZMO_HANDLE_CENTER;
                } else {
                    drawn = h <= editor::GIZMO_PLANE_YZ;
                }
                if drawn {
                    let anchor = editor::gizmo_handle_pos(h, center, arm);
                    let ax, ay, afront =
                        editor::world_to_px(vpm, anchor, shell.vp_w, shell.vp_h);
                    if afront {
                        let ddx = ax - px;
                        let ddy = ay - py;
                        let dist = sqrt(ddx * ddx + ddy * ddy);
                        if dist < best_d {
                            best_d = dist;
                            hit.kind = 2;
                            hit.ent = sel.entity;
                            hit.handle = h;
                        }
                    }
                }
                h += 1;
            }
            if hit.kind == 2 { return hit; }
        }
    }
    // Else the entity under the cursor.
    let e = editor::pick_at(entries,
        editor::screen_ray(ecam, vx, vy, sw, sh));
    if e != scene::ENTITY_NONE {
        hit.kind = 1;
        hit.ent = e;
    }
    return hit;
}

fn drop_frames(handles: u64[>..]&) {
    for h in handles {
        var fb = render::Framebuffer { handle: h, error: [] };
        render::framebuffer_destroy(fb);
    }
    handles.clear();
}

fn make_frames(handles: u64[>..]&, d: render::VkDevice&, rp: render::RenderPass&,
               sc: render::Swapchain&) {
    var i: i32 = 0;
    while i < sc.image_count {
        var fb = render::framebuffer_create(d, rp, sc, i);
        if fb.handle == 0 { break; }
        handles.push(fb.handle);
        i += 1;
    }
}

fn main() {
    var v: u8[>..] = [];
    engine::version(v);
    print("engine ", v, " · M5 sample game: the playable level");

    // --- config: defaults -> level file -> CLI (the M0-T10 layering) ---------------
    var cfg = engine::default_config();
    engine::load_config_file(cfg, "examples/05_game/config.json");
    var cli: (const u8[:])[>..] = [];
    for a in args() { cli.push(a); }
    engine::config_apply_args(cfg, cli[..]);
    var trace_env: u8[>..] = [];
    let trace = env("GOOSE_SAMPLE_TRACE", trace_env)
            && trace_env.len == 1 && trace_env[0] == 49;

    // --- init: window (or headless fallback) + device + swapchain -------------------
    guard engine::init(cfg) else {
        print("FATAL: engine::init failed (no window, no Vulkan)");
        exit(1);
    }
    var sc = engine::swapchain();
    var d = engine::device();
    var w = engine::window();

    // The validation baseline (04_physics'): the loader forwards ICD
    // init failures as ERROR-severity messages during enumeration —
    // the gate below is the DELTA over setup + the loop.
    var verr0: i64 = 0;
    if cfg.validation && d.handle != 0 {
        verr0 = render::validation_errors(d);
    }

    // --- the level: build -> SAVE -> clear -> LOAD (the R-EXT-4 path) ---------------
    // The scene side is built, saved to the level file, then cleared
    // and reloaded from those bytes BEFORE any physics attaches — the
    // in-process world-reload workflow (ADR-08) exercised for real.
    // The handles survive the cycle (the format carries slot + gen).
    var lvl = build_level();
    let saved = scene::save();
    if !write_file(LEVEL_PATH, saved) {
        print("WARN: level file unwritable (", LEVEL_PATH,
              ") — playing the in-memory scene");
    }
    scene::clear();
    var rbuf:   u8[>..] = [];
    var loaded: i32     = -1;
    var reloaded = false;
    if read_file(LEVEL_PATH, rbuf) {
        loaded = scene::load(rbuf);
        reloaded = loaded == 0;
    }
    if !reloaded {
        print("WARN: level reload failed (", loaded,
              ") — rebuilding the in-memory scene");
        lvl = build_level();
    } else {
        print("level: ", lvl.count, " entities · ", LEVEL_PATH,
              " (", saved.len, " bytes, saved -> cleared -> reloaded)");
    }

    // The game-side Store<Pickup>: seeded AFTER the load (the scene
    // file carries the engine's components only — ADR-07's split).
    var store = scene::store_new<Pickup>();
    scene::store_set(store, lvl.orb1, Pickup { value: 10, collected: false });
    scene::store_set(store, lvl.orb2, Pickup { value: 20, collected: false });
    scene::store_set(store, lvl.orb3, Pickup { value: 30, collected: false });

    // --- the physics: bodies from the (re)loaded components + the hinge + the character
    let world = physics::world_create();
    if world == 0 {
        print("FATAL: physics::world_create failed");
        engine::shutdown();
        exit(1);
    }
    var ph = attach_physics(world, lvl);

    // --- the camera: the FP controller over the window's event stream ---------------
    var cam = camera::camera_new();
    cam.pos = SPAWN + vec3<f64> { 0.0, EYE, 0.0 };
    var st = camera::fp_new(w.handle, false);
    st.cfg.fly = false;      // gravity mode — the character walks
    st.cfg.eye_offset = EYE; // the camera rides the feet + 1.6 m
    st.cfg.move_speed = 4.0;
    camera::fp_bind_physics(st, world, ph.ch);

    // --- the play state ----------------------------------------------------------------
    var dir = Director { .. };
    var score: i64 = 0;
    var won = false;
    var flash_on = true;
    var prev_marble = MARBLE_POS; // the kick delta's base
    var total_dt = 0.0;
    var total_steps: i64 = 0;

    // --- input wiring state (04_physics': the raw scan is the capture/
    // reset/interrupt layer; the ACTION layer owns the movement) ---------
    var cur_x: f64 = 0.0;
    var cur_y: f64 = 0.0;
    var cur_valid = false;
    var interrupted = false;
    var reset_flag = false;

    // The action layer: define + bind + context-gate + the bindings
    // file (user wins, else the bundled one). The skeleton called this
    // before its run loop; the T11 rewrite dropped the call and the
    // windowed input went dead with it — the headless gauntlet never
    // queries the action layer (the director is a pure function of the
    // frame number), so CI stayed green while WASD/jump/F/pause/slow-mo
    // did nothing in a window. R kept working: it is raw-scanned from
    // w.events, not an action.
    let n_actions = setup_input();
    print("actions: ", n_actions, " defined");

    // --- render setup: the flat-color boxes under the sun + flashlight ---------------
    var sw: i32 = 0;
    var sh: i32 = 0;
    var rendered = false;
    var rp = render::RenderPass { handle: 0, error: [] };
    var pipe = render::Pipeline { handle: 0, uniform_size: 0, error: [] };
    var cube_mesh = default<assets::GpuMesh>();
    var rb = render::Readback { handle: 0, error: [] };
    var fbh:     u64[>..] = [];
    var frame48: f32[48]  = [0.0; 48];
    var tex5:    u64[>..] = [0, 0, 0, 0, 0];
    var samp5:   u64[>..] = [0, 0, 0, 0, 0];
    let mat_floor = mat_color(0.42, 0.44, 0.48);
    let mat_wall = mat_color(0.55, 0.52, 0.50);
    let mat_ped = mat_color(0.62, 0.30, 0.24);
    let mat_post = mat_color(0.50, 0.20, 0.18);
    let mat_stop = mat_color(0.30, 0.30, 0.32);
    let mat_plank = mat_color(0.30, 0.68, 0.33);
    let mat_ball = mat_color(0.25, 0.75, 0.85);
    let mat_orb = mat_color(1.00, 0.85, 0.25);
    // The physics debug overlay's material (M6-T10; 04_physics's /
    // 194's: emissive 4 — clamps to white on the direct path; zero
    // lights -> exact). The overlay draws flat, unlit.
    var mat_dbg: f32[16] = [1.0, 1.0, 1.0, 1.0,
                            0.0, 1.0,
                            0.0, 0.0,
                            4.0, 4.0, 4.0, 0.0,
                            1.0, 1.0, 0.0, 0.0];
    // The editor grid (M6-T3): green (albedo AND emissive — reads under
    // the sun and in shadow alike) + the world lift 1 cm above the
    // floor's top face (the grid's own plane is y = 0; a coplanar grid
    // would z-fight the floor's surface).
    let mat_grid = mat_color(0.25, 0.80, 0.40);
    var wgrid: f32[16] = [1.0, 0.0, 0.0, 0.0,
                          0.0, 1.0, 0.0, 0.0,
                          0.0, 0.0, 1.0, 0.0,
                          0.0, 0.01, 0.0, 1.0];

    if sc.handle != 0 && d.handle != 0 {
        let info = render::info(sc);
        sw = info.width;
        sh = info.height;
        print("swapchain: ", sw, "x", sh, " · ", info.image_count,
              " images · fmt ", info.format);

        let cverts = cube_verts();
        let cidx: u32[36] = [
            0, 1, 2, 0, 2, 3, 4, 5, 6, 4, 6, 7,
            8, 9, 10, 8, 10, 11, 12, 13, 14, 12, 14, 15,
            16, 17, 18, 16, 18, 19, 20, 21, 22, 20, 22, 23,
        ];
        cube_mesh = assets::mesh_upload(d.handle, cverts, 24, cidx, 36);
        if cube_mesh.handle == 0 || !assets::mesh_wait(cube_mesh) {
            print("WARN: cube mesh upload failed: ", assets::last_error());
        }

        // D32 depth, not D16 (issue #3): the level is stacked boxes, so
        // every resting contact is an exactly-coplanar face pair (box
        // bottoms vs the floor top, the marble's base vs the plank top).
        // Culling is off engine-wide (M0-T9's winding-agnostic
        // convention), so those pairs rasterize against each other; on
        // D16 the ~5-40 mm depth quantum at room scale let interpolation
        // rounding flip the winner over broad patches — driver-dependent
        // "see inside the cubes" + flicker on camera move. D32's ~256x
        // finer quantum sinks the fight below visibility (the fix's
        // regression view: the NW corner looking back at the seesaw).
        rp = render::render_pass_create(d, info.format, 126);
        pipe = render::mesh_pipeline_lights(d, rp);
        rb = render::readback_create(d, sc, sw, sh);
        make_frames(fbh, d, rp, sc);
        rendered = cube_mesh.handle != 0 && rp.handle != 0
                && pipe.handle != 0 && rb.handle != 0
                && fbh.len == info.image_count;
        if !rendered { print("render setup failed — loop runs window-only"); }
    } else {
        print("no swapchain (no Vulkan runtime?) — window-only mode");
    }

    // Windowless runs must fail loudly (the CI gate must not pass on a
    // stale artifact); windowed runs degrade like the other demos.
    if !rendered && (engine::headless() || w.handle == 0) {
        print("FATAL: render setup failed in windowless mode");
        engine::shutdown();
        exit(1);
    }
    // The cap: headless runs (the CI goldens) and degraded runs must
    // terminate; a rendered windowed run stays uncapped.
    var capped = engine::headless() || !rendered;
    // M6-T11: --stats outside the editor prints a stats line every 60
    // frames (the editor shows the Stats panel instead).
    let stats_cli = cfg.stats;

    // --- editor mode (opt-in: --editor / config "editor") -------------------------
    // M6-T2's entry + M6-T3's viewport: the editor shell (menu bar +
    // docked panels) over the 3D viewport — the scene renders through
    // the viewport's offscreen chain (scene -> RGBA16F HDR -> tonemap
    // -> RGBA8 LDR) and the shell's Viewport panel displays the LDR as
    // an image (Shell.viewport_tex). The non-editor path is untouched
    // (the CI goldens run it); editor mode needs a device and degrades
    // to the non-editor run without one.
    var editor_mode = cfg.editor && rendered;
    if cfg.editor && !rendered {
        print("WARN: --editor needs a device — running non-editor");
    }
    var ec = imgui::Context { ctx: 0, error: [] };
    var atlas = default<assets::Texture>();
    var atlas_samp: u64 = 0;
    var vpcam = editor::viewport_new();
    var grid_mesh = default<assets::GpuMesh>();
    var shell = editor::shell_new();
    // M6-T13: the keybinding panel's Save writes the game's profile
    // ($XDG_CONFIG_HOME/05_game/bindings.json — the file setup_input
    // loads at the next launch, so a rebind survives).
    editor::kb_set_profile(shell, GAME_NAME);
    // M6-T11: --stats shows the profiler's Stats panel at startup (the
    // View menu toggles it from here on).
    if cfg.stats { shell.show_stats = 1; }
    var vg = default<editor::ViewportGpu>();
    // M6-T8's material preview: a dedicated offscreen chain at the
    // preview's size + the preview sphere (a failed build leaves the
    // handles at 0 — the draw branch skips the preview image then) +
    // the static preview camera's frame block + the identity world.
    var pv = default<editor::ViewportGpu>();
    var pv_sphere = default<assets::GpuMesh>();
    var pframe: f32[48] = [0.0; 48];
    var pworld: f32[16] = [0.0; 16];
    // M6-T15: the animation preview — the demo rig (char.glb: the
    // skeleton + Walk/Idle clips + the panel's state machine), the
    // second offscreen chain + its skin pipeline, the skinned mesh,
    // the preview frame block + identity world + bone palette. A
    // failed build degrades to no preview image (the panel's controls
    // still run on whatever did load) — the material preview's
    // precedent.
    var adoc = default<assets::GltfDoc>();
    var askel: u32 = 0;
    var amac:  u32 = 0;
    var anim_mesh = default<assets::GpuMesh>();
    var apv = default<editor::ViewportGpu>();
    var pipe_skin = render::Pipeline { handle: 0, uniform_size: 0,
                                       error: [] };
    var aframe: f32[48]   = [0.0; 48];
    var aworld: f32[16]   = [0.0; 16];
    var apal:   f32[1024] = [0.0; 1024];
    // M6-T4's selection/gizmo state (the cursor-free editor interaction):
    // the selection bundle, the gizmo's meshes, the in-progress drag,
    // the per-frame pick table, and the deferred click (the event loop's
    // hit-test result — the draw branch consumes it with the current
    // frame's camera).
    var gizmo_meshes = default<editor::GizmoMeshes>();
    var sel = editor::selection_new();
    var drag_entity = scene::ENTITY_NONE;
    var click_x: f64 = 0.0;
    var click_y: f64 = 0.0;
    var click_ctrl = false;
    var left_down = false;
    var ui_events: engine::Event[>..] = [];
    var pick_entries: editor::PickEntry[>..] = [];
    var ed_action = 0;        // 0 none, 1 select, 2 drag, 3 toggle (M6-T6)
    var ed_action_ent:    u32 = 0;
    var ed_action_handle: i32 = -1;
    var orbit_start = 0.0;
    var prev_play = editor::PLAY_STOPPED; // M6-T9: the session's last state
    var rp_ui = render::RenderPass { handle: 0, error: [] };
    var pipe_ui = render::Pipeline { handle: 0, uniform_size: 0, error: [] };
    var fbh_ui: u64[>..] = [];
    var density: f64 = 1.0;
    if editor_mode {
        let einfo = render::info(sc);
        var logical_w: i32 = 0;
        var logical_h: i32 = 0;
        if engine::window_size(w, logical_w, logical_h) && logical_h > 0
                && einfo.height > logical_h {
            density = einfo.height as f64 / logical_h;
        }
        // The imgui context (docking is enabled by shell_init).
        ec = imgui::context_create_scaled(density as f32);
        if ec.ctx == 0 {
            print("FATAL: imgui context failed: ", imgui::last_error());
            engine::shutdown();
            exit(1);
        }
        // The font atlas: bake -> upload (srgb = false — glyph coverage
        // data, not albedo; 40_imgui's pattern) -> the linear/clamp
        // sampler the atlas commands bind.
        var aw: i32 = 0;
        var ah: i32 = 0;
        if imgui::font_atlas_fetch(ec, aw, ah) != imgui::ERR_OK
                || aw <= 0 || ah <= 0 {
            print("FATAL: font atlas bake failed: ", imgui::last_error());
            engine::shutdown();
            exit(1);
        }
        atlas = assets::texture_upload_rgba(d.handle, aw, ah,
                                            imgui::font_atlas_pixels(), false);
        if atlas.handle == 0 || !assets::texture_wait(atlas) {
            print("FATAL: font atlas upload failed: ", assets::last_error());
            engine::shutdown();
            exit(1);
        }
        atlas_samp = assets::sampler_create(d.handle, assets::FILTER_LINEAR,
                        assets::FILTER_LINEAR, assets::WRAP_CLAMP_TO_EDGE,
                        assets::WRAP_CLAMP_TO_EDGE, 1);
        // The shell: docking + the layout file (R-EDIT-13); the Viewport
        // panel docks into the central node once viewport_tex is set.
        if editor::shell_init(shell, ec, editor::layout_path("05_game"))
                != imgui::ERR_OK {
            print("FATAL: shell init failed");
            engine::shutdown();
            exit(1);
        }
        // The viewport's offscreen chain at the swapchain's size + the
        // grid at the viewport's config (size/spacing).
        vg = editor::viewport_gpu_new(d, einfo.width, einfo.height);
        if !vg.ok {
            print("FATAL: viewport GPU setup failed");
            engine::shutdown();
            exit(1);
        }
        shell.viewport_tex = vg.ldr as i64;
        // M6-T8: the material preview chain + sphere + the static
        // preview camera's frame block (a three-quarter view of the
        // unit sphere at the origin; the square aspect matches the
        // square chain). The preview draws under the scene's light
        // list (the material editor's point: the material as the scene
        // sees it). A failed chain/sphere build degrades to no preview
        // image — the panels still run.
        pv = editor::viewport_gpu_new(d, MAT_PREVIEW_PX, MAT_PREVIEW_PX);
        pv_sphere = editor::mat_preview_mesh_new(d.handle);
        var pcap = camera::Camera {
            pos:        vec3<f64> { 0.0, 0.55, 2.3 },
            yaw:        0.0,
            pitch:      -detmath::atan2(0.55, 2.3), // look down at the origin
            fov_deg:    45.0,
            near:       0.1,
            far:        20.0,
            ortho:      false,
            ortho_size: 5.0,
            flags:      camera::F_CAM_MAIN,
        };
        let pvf = mat4_f32(camera::view(pcap));
        let ppf = mat4_f32(camera::projection(pcap, 1.0));
        var pk: i64 = 0;
        while pk < 16 {
            pframe[pk] = pvf[pk];
            pframe[pk + 16] = ppf[pk];
            pk += 1;
        }
        pframe[40] = pcap.pos.x as f32;
        pframe[41] = pcap.pos.y as f32;
        pframe[42] = pcap.pos.z as f32;
        pworld[0] = 1.0;
        pworld[5] = 1.0;
        pworld[10] = 1.0;
        pworld[15] = 1.0;
        // M6-T15: the animation preview rig — char.glb (03_anim's
        // fixture: the Walk/Idle clips on a skinned quad). The
        // skeleton + clips + the panel's state machine + the skinned
        // mesh + the preview chain's skin pipeline + the frame block
        // (the directional light 03_anim's: +Z toward the quad's
        // face, white). Every failed step leaves its handle at 0 —
        // the draw branch skips the preview image then.
        adoc = assets::gltf_load_mem(CHAR_GLB);
        if adoc.handle != 0 {
            askel = anim::skeleton_load(adoc, 0);
            if askel != 0 {
                // Every animation in the document, in order; the first
                // one seeds the panel.
                var nac = assets::gltf_anim_count(adoc);
                var ai:         i32 = 0;
                var first_clip: u32 = 0;
                while ai < nac {
                    let cl = anim::clip_load(adoc, ai, askel);
                    if cl != 0 && first_clip == 0 { first_clip = cl; }
                    ai += 1;
                }
                // The panel's state machine: one state per bound clip
                // (the list view's content — R-EDIT-8's linear
                // fallback); the entry is the first.
                amac = anim::machine_new(askel);
                if amac != 0 {
                    ai = 1;
                    while ai <= anim::clip_count() {
                        let cl = ai as u32;
                        if anim::clip_skeleton(cl) == askel {
                            let cn = anim::clip_name(cl);
                            if cn.len > 0 {
                                anim::machine_add_state(amac, cn, cl,
                                      anim::LOOP_WRAP, 1.0);
                            } else {
                                var sn: u8[>..] = [];
                                format(sn, "State ", ai);
                                anim::machine_add_state(amac, sn, cl,
                                      anim::LOOP_WRAP, 1.0);
                            }
                        }
                        ai += 1;
                    }
                    anim::machine_set_entry(amac, 0);
                }
                if first_clip != 0 {
                    editor::anim_select_clip(shell, first_clip);
                }
                shell.anim_machine = amac;
                // The skinned mesh (03_anim's asset path).
                let sverts = assets::gltf_prim_verts(adoc, 0, 0);
                let sidx = assets::gltf_prim_indices(adoc, 0, 0);
                let sskin = assets::gltf_prim_skin_verts(adoc, 0, 0);
                anim_mesh = assets::mesh_upload_skin(d.handle, sverts, 4,
                                                     sskin, sidx,
                                                     sidx.len);
                if anim_mesh.handle != 0
                        && !assets::mesh_wait(anim_mesh) {
                    print("WARN: anim preview mesh upload failed: ",
                          assets::last_error());
                }
            }
            // The preview chain + its skin pipeline (the palette rides
            // draw_mesh's lights slot — the skin variant's binding).
            apv = editor::viewport_gpu_new(d, ANIM_PREVIEW_PX,
                                           ANIM_PREVIEW_PX);
            if apv.ok {
                var rp_as = editor::viewport_rp_scene(apv);
                pipe_skin = render::mesh_pipeline_skin(d, rp_as);
            }
            // The frame block: the preview camera's view/proj + the
            // directional light + cam_pos (150_skinning's 48-float
            // layout). The camera: a slightly-elevated view of the rig
            // at the origin (the material preview's framing shape).
            var acam = camera::Camera {
                pos:        vec3<f64> { 0.0, 0.5, 2.8 },
                yaw:        0.0,
                pitch:      -detmath::atan2(0.5, 2.8), // look down at the origin
                fov_deg:    60.0,
                near:       0.1,
                far:        20.0,
                ortho:      false,
                ortho_size: 5.0,
                flags:      camera::F_CAM_MAIN,
            };
            let avf = mat4_f32(camera::view(acam));
            let apf = mat4_f32(camera::projection(acam, 1.0));
            var ak: i64 = 0;
            while ak < 16 {
                aframe[ak] = avf[ak];
                aframe[ak + 16] = apf[ak];
                ak += 1;
            }
            aframe[32] = 0.0;
            aframe[33] = 0.0;
            aframe[34] = 1.0; // light_dir +Z (toward the quad's face)
            aframe[36] = 1.0;
            aframe[37] = 1.0;
            aframe[38] = 1.0; // white light
            aframe[40] = acam.pos.x as f32;
            aframe[41] = acam.pos.y as f32;
            aframe[42] = acam.pos.z as f32;
            aworld[0] = 1.0;
            aworld[5] = 1.0;
            aworld[10] = 1.0;
            aworld[15] = 1.0;
        }
        grid_mesh = editor::grid_mesh_new(d.handle, vpcam.grid_size,
                                          vpcam.grid_spacing);
        // The gizmo/outline meshes (M6-T4): a failed build leaves the
        // handles at 0 — the draw branch skips the overlays then (the
        // grid_mesh.error's degradation, without the FATAL: the editor
        // still runs, minus the overlays).
        gizmo_meshes = editor::gizmo_meshes_new(d.handle);
        // The present pass: color-only (the overlay composites over
        // everything — 40_imgui's pattern) + the imgui pipeline + the
        // overlay's framebuffers (the scene no longer draws to the
        // swapchain in editor mode — the mesh pass above stays created
        // but unused; the teardown drops both).
        rp_ui = render::render_pass_create(d, einfo.format, 0);
        pipe_ui = render::imgui_pipeline(d, rp_ui);
        make_frames(fbh_ui, d, rp_ui, sc);
        if atlas_samp == 0 || rp_ui.handle == 0 || pipe_ui.handle == 0
                || grid_mesh.error || fbh_ui.len != einfo.image_count {
            print("FATAL: editor present setup failed");
            engine::shutdown();
            exit(1);
        }
        print("editor: shell + viewport (", einfo.width, "x", einfo.height,
              " offscreen) — click: select/drag · 1/2/3: gizmo mode · ",
              "G: snap · empty click: capture · Esc: release");
    }

    // --- run: hash -> input -> director -> camera -> kick -> tick ->
    //          collect -> drain -> lights -> draw -------------------------------
    var f: i64 = 0;
    var generation = engine::swapchain_generation();
    let initial_format = sc.format;
    engine::run() { dt => {
        total_dt = total_dt + dt;
        if capped && engine::frame_count() >= FRAME_CAP {
            engine::request_close();
        }

        // M6-T11: the frame's draw counters start empty (the record at
        // the frame's end reads them; the Stats panel / --stats show
        // them).
        render::stats_reset();

        // The hash frame: iteration f's start holds the state after
        // exactly f ticks (iterations 0..f-1 each stepped once) — at
        // 600 that is the gate. The golden saves one frame late
        // (save_golden's note): iteration 599's submitted frame IS the
        // hash state.
        if f == HASH_FRAME {
            save_golden(sc, rb, "sample_golden.ppm", f);
            let h = state_hash(world, lvl.plank, lvl.marble, ph.ch,
                               score, flash_on);
            print("SAMPLE_HASH ", hex16(h), " score=", score,
                  " flash=", if flash_on { 1 } else { 0 },
                  " won=", if won { 1 } else { 0 });
        }

        // The hash above reads the previous frame. Recreate waits for idle,
        // so its readback and image views can now be retired safely.
        if rendered && generation != engine::swapchain_generation() {
            generation = engine::swapchain_generation();
            drop_frames(fbh);
            drop_frames(fbh_ui);
            render::readback_destroy(rb);
            if sc.format == initial_format {
                rb = render::readback_create(d, sc, sc.width, sc.height);
                if editor_mode {
                    // Keep the offscreen viewport at its original resolution.
                    make_frames(fbh_ui, d, rp_ui, sc);
                } else {
                    sw = sc.width;
                    sh = sc.height;
                    make_frames(fbh, d, rp, sc);
                }
            }
            rendered = rb.handle != 0 && (if editor_mode { fbh_ui.len } else { fbh.len }) == sc.image_count;
            if !rendered {
                print("FATAL: cannot rebuild swapchain targets: ", render::last_error());
                engine::request_close();
            }
        }

        // 0. Play-mode transitions (M6-T9, R-EDIT-6): the editor's play
        //    UI owns the state machine + the scene snapshot; the game
        //    owns the world side. A session start/end (STOPPED <->
        //    PLAYING/PAUSED) resets it: the physics re-attaches from
        //    the current (start) or restored/kept (stop) scene — the
        //    R-reset template minus the file reload — and the game
        //    state re-seeds for a fresh session. (R-reset mid-session
        //    restarts the world against the reloaded level; the
        //    session's snapshot still anchors a later Stop.)
        if editor_mode {
            let ps = editor::play_state();
            if ps != prev_play {
                let from = prev_play;
                prev_play = ps;
                let was_stopped = from == editor::PLAY_STOPPED;
                let is_stopped = ps == editor::PLAY_STOPPED;
                if was_stopped != is_stopped {
                    physics::world_reset(world);
                    ph = attach_physics(world, lvl);
                    camera::fp_bind_physics(st, world, ph.ch);
                    store = scene::store_new<Pickup>();
                    scene::store_set(store, lvl.orb1,
                                     Pickup { value: 10, collected: false });
                    scene::store_set(store, lvl.orb2,
                                     Pickup { value: 20, collected: false });
                    scene::store_set(store, lvl.orb3,
                                     Pickup { value: 30, collected: false });
                    dir = Director { .. };
                    score = 0;
                    won = false;
                    flash_on = true;
                    prev_marble = MARBLE_POS;
                    var lt, lok = scene::light_get(lvl.flash);
                    if lok {
                        lt.intensity = FLASH_INT;
                        scene::light_set(lvl.flash, lt);
                    }
                    if is_stopped {
                        // The selection rode the session — clear it (a
                        // discarded play entity may be selected).
                        editor::sel_clear(sel);
                        sel.hover = scene::ENTITY_NONE;
                    }
                }
            }
        }
        // The game block runs only during a session (the editor's edit
        // mode is at rest); non-editor runs are always "playing" (the
        // golden path is untouched).
        let playing = !editor_mode
                || editor::play_state() != editor::PLAY_STOPPED;

        // 1. Input: fold this frame's snapshot, then update — queries
        //    read the one stable snapshot (R-INP-7). engine::run has
        //    already pumped the window before the block.
        profiler::begin("input");
        input::feed_all(w.events);
        input::update();
        profiler::end("input");
        var inp = camera::FrameInput { .. };
        let sf, sf_ok = input::action_state("move_forward");
        let sb, sb_ok = input::action_state("move_back");
        let sl, sl_ok = input::action_state("move_left");
        let sr, sr_ok = input::action_state("move_right");
        if sf_ok && sf.held { inp.forward = inp.forward + 1.0; }
        if sb_ok && sb.held { inp.forward = inp.forward - 1.0; }
        if sr_ok && sr.held { inp.right = inp.right + 1.0; }
        if sl_ok && sl.held { inp.right = inp.right - 1.0; }

        // ImGui processes queued mouse events at NewFrame. Only its image
        // item owns viewport clicks, even when a popup covers the scene.
        if editor_mode && shell.vp_clicked && !st.captured {
            shell.vp_clicked = false;
            let hit = ed_hit_test(vpcam, cam, shell, pick_entries, sel,
                                  sw as f64, sh as f64, click_x, click_y, density);
            if hit.kind == 2 && left_down {
                ed_action = 2;
                ed_action_ent = hit.ent;
                ed_action_handle = hit.handle;
                orbit_start = hit.angle;
            } else if hit.kind == 1 {
                ed_action = if click_ctrl { 3 } else { 1 };
                ed_action_ent = hit.ent;
            } else if hit.kind == 0 && click_x >= shell.vp_x
                    && click_x < shell.vp_x + shell.vp_w
                    && click_y >= shell.vp_y && click_y < shell.vp_y + shell.vp_h {
                inp.capture_pressed = true;
            }
        }

        // GLFW reports points. ImGui and viewport picking both use pixels.
        // Keep the original event stream for gameplay and relative look.
        var sx: f32 = 1.0;
        var sy: f32 = 1.0;
        if editor_mode {
            ui_events.clear();
            var ww: i32 = 0;
            var wh: i32 = 0;
            if engine::window_size(w, ww, wh) && ww > 0 && wh > 0 {
                sx = sc.width as f32 / ww as f32;
                sy = sc.height as f32 / wh as f32;
            }
            for ev in w.events {
                match ev {
                    Cursor c => { ui_events.push(engine::Event.Cursor {
                        x: c.x * sx, y: c.y * sy }); },
                    _ => { ui_events.push(ev); },
                }
            }
        }

        // The raw layer: the capture toggle (Esc), the R reset, the
        // mouse deltas (captured only), and the scripted-run interrupt
        // (any gameplay action held or pressed — the action layer
        // resolves the keys, so rebinds stay honest).
        for ev in w.events {
            match ev {
                Key kk => {
                    if kk.action == input::ACT_PRESS {
                        if kk.key == input::KEY_R { reset_flag = true; }
                        if kk.key == input::KEY_ESCAPE {
                            inp.capture_pressed = !editor_mode || st.captured;
                            if editor_mode {
                                // Cancel both a queued grab and a live drag. Ignore
                                // the held button until the next press.
                                left_down = false;
                                ed_action = 0;
                                if sel.drag.active {
                                    var original, _ = scene::transform_get(drag_entity);
                                    original.pos = sel.drag.start_pos;
                                    original.rot = sel.drag.start_rot;
                                    original.scale = sel.drag.start_scale;
                                    original.dirty = true;
                                    scene::transform_set(drag_entity, original);
                                    editor::gizmo_drag_end(sel.drag);
                                    drag_entity = scene::ENTITY_NONE;
                                }
                            }
                        }
                        if editor_mode && !sel.drag.active && ed_action != 2 {
                            // M6-T4's gizmo keys: 1/2/3 pick the mode,
                            // G cycles the snap (0 -> 0.25 -> 0.5 -> 1).
                            if kk.key == input::KEY_1 {
                                sel.mode = editor::GIZMO_TRANSLATE;
                            }
                            if kk.key == input::KEY_2 {
                                sel.mode = editor::GIZMO_ROTATE;
                            }
                            if kk.key == input::KEY_3 {
                                sel.mode = editor::GIZMO_SCALE;
                            }
                            if kk.key == input::KEY_G {
                                if sel.snap == 0.0 { sel.snap = 0.25; }
                                else if sel.snap == 0.25 { sel.snap = 0.5; }
                                else if sel.snap == 0.5 { sel.snap = 1.0; }
                                else { sel.snap = 0.0; }
                            }
                        }
                    }
                },
                MouseButton b => {
                    if b.button == MOUSE_LEFT {
                        if b.action == input::ACT_PRESS && !st.captured {
                            if editor_mode {
                                left_down = true;
                                click_x = cur_x;
                                click_y = cur_y;
                                click_ctrl = (b.mods & input::MOD_CONTROL) != 0;
                            } else {
                                inp.capture_pressed = true;
                            }
                        }
                        if b.action == input::ACT_RELEASE && editor_mode {
                            left_down = false;
                            if ed_action == 2 { ed_action = 0; }
                            editor::gizmo_drag_end(sel.drag);
                            drag_entity = scene::ENTITY_NONE;
                        }
                    }
                },
                Cursor c => {
                    if editor_mode || st.captured {
                        // M6-T4: the editor tracks the cursor even
                        // cursor-free (the hover pick); the look deltas
                        // stay captured-only.
                        if st.captured && cur_valid {
                            inp.mouse_dx = inp.mouse_dx + (c.x as f64 - cur_x);
                            inp.mouse_dy = inp.mouse_dy + (c.y as f64 - cur_y);
                        }
                        cur_x = if st.captured { c.x as f64 } else { (c.x * sx) as f64 };
                        cur_y = if st.captured { c.y as f64 } else { (c.y * sy) as f64 };
                        cur_valid = true;
                    }
                },
                _ => {}, // Closed/Resized/Char/Scroll/Unknown: not the game's
            }
        }
        if (sf_ok && sf.held) || (sb_ok && sb.held)
                || (sl_ok && sl.held) || (sr_ok && sr.held) {
            interrupted = true;
        }
        input::when_pressed("jump") { interrupted = true; inp.jump = true; };

        // 2. The R reset: the world reload through the saved bytes
        //    (ADR-08's in-process path, mid-play): world_reset drops
        //    the bodies/constraints/character; clear + load restores
        //    the level file's entities; the Store re-seeds; the
        //    physics re-attaches; the camera rebinds.
        if reset_flag {
            reset_flag = false;
            physics::world_reset(world);
            scene::clear();
            var rb2: u8[>..] = [];
            var ok2 = false;
            if read_file(LEVEL_PATH, rb2) {
                ok2 = scene::load(rb2) == 0;
            }
            if !ok2 {
                print("WARN: reset reload failed — rebuilding");
                // build_level clears + rebuilds; the handles are the
                // same order, so lvl stays valid.
                lvl = build_level();
            }
            // The Store re-seeds (the game-side component; the scene
            // file carries the engine's components only — ADR-07).
            store = scene::store_new<Pickup>();
            scene::store_set(store, lvl.orb1, Pickup { value: 10, collected: false });
            scene::store_set(store, lvl.orb2, Pickup { value: 20, collected: false });
            scene::store_set(store, lvl.orb3, Pickup { value: 30, collected: false });
            ph = attach_physics(world, lvl);
            camera::fp_bind_physics(st, world, ph.ch);
            dir = Director { .. };
            score = 0;
            won = false;
            flash_on = true;
            prev_marble = MARBLE_POS;
            print("reset: world + scene reloaded (frame=", f, ")");
        }

        // 3. The fixed-step hook (the frozen contract's PULL — read at
        //    the top). Headless: exactly one step per frame (the
        //    deterministic 60 Hz sim — the free-spin wall clock would
        //    report 0). Windowed: the engine's accumulator (real-time
        //    correct; pause/slow-mo scale through it).
        let headless = engine::headless();
        var steps = if headless { 1 } else { engine::last_fixed_steps() };
        var alpha = if headless { 1.0 } else { engine::fixed_alpha() };

        // 4. The scripted director until the player takes over (or the
        //    hash frame passes); after that, the window's live input.
        //    Headless: FIXED_DT per frame (the sim's clock); windowed:
        //    the scaled game dt (pause freezes, slow-mo stretches).
        let cam_dt = if headless { FIXED_DT } else { dt };
        // The navigation clock (M6-T9): the unscaled one while the
        // session is stopped or paused (R-LOOP-2: the editor/render
        // time runs on — the viewport keeps flying at wall speed), the
        // game clock while playing.
        let nav_dt = if !editor_mode
                || editor::play_state() == editor::PLAY_PLAYING {
            cam_dt
        } else {
            engine::unscaled_dt()
        };
        let feet0 = physics::character_get_position(world, ph.ch);
        var scripted = playing && f < HASH_FRAME && !interrupted;
        if scripted {
            let marble_t, mok = scene::transform_get(lvl.marble);
            let mp = if mok { marble_t.pos } else { MARBLE_POS };
            let so = dir_step(dir, feet0, mp, won);
            cam.yaw = so.yaw;
            cam.pitch = 0.0;
            inp.forward = so.forward;
            inp.right = so.right;
            inp.jump = so.jump;
        }

        // 5. The character: camera::update's physics mode drives it
        //    (the gravity/jump policy + the camera riding the feet).
        //    Stopped: dt 0 — the capture toggle still runs (the
        //    viewport's focus follows it) but the character stays put.
        if editor_mode && inp.capture_pressed { cur_valid = false; }
        camera::update(cam, st, inp, if playing { cam_dt } else { 0.0 });

        // 6. The kick policy (before the step — the impulse lands in
        //    THIS frame's tick, the 04_physics order).
        let feet = physics::character_get_position(world, ph.ch);
        if playing {
            prev_marble = kick_marble(world, ph.ch, lvl.marble, ph.marble_h,
                                      feet, prev_marble);
        }

        // 7. The sim: the tick (the step(s) + the interpolated render
        //    poses — what the draw shows is what the hash counts).
        if playing {
            profiler::begin("physics");
            physics::tick(world, steps, alpha);
            profiler::end("physics");
            total_steps = total_steps + steps as i64;
        }

        // 8. The collection: live Store<Pickup> entries within
        //    PICK_RADIUS of the feet retire + delete; the bus carries
        //    the deaths (the drain below scores them).
        profiler::begin("scene");
        let orbs: u32[3] = [lvl.orb1, lvl.orb2, lvl.orb3];
        var oi: i64 = 0;
        // Stopped: the collection halts (the at-rest scene is the
        // edit surface — a pickup must not retire behind the editor's
        // back).
        while playing && oi < 3 {
            let e = orbs[oi];
            let p, pok = scene::store_get(store, e);
            if pok && !p.collected {
                let t, tok = scene::transform_get(e);
                if tok {
                    let dx = t.pos.x - feet.x;
                    let dy = t.pos.y - feet.y;
                    let dz = t.pos.z - feet.z;
                    let d2 = dx * dx + dy * dy + dz * dz;
                    if d2 < PICK_RADIUS * PICK_RADIUS {
                        scene::store_remove(store, e);
                        scene::entity_delete(e);
                    }
                }
            }
            oi += 1;
        }

        // 9. The drain: EV_ENTITY_DESTROYED on an orb handle scores
        //    (the bus is the record — R-LOOP-3); the win fires once.
        scene::event_each() { ev =>
            if ev.kind == scene::EV_ENTITY_DESTROYED {
                var di: i64 = 0;
                while di < 3 {
                    if ev.entity == orbs[di] { score = score + 1; }
                    di += 1;
                }
            }
        };
        if score >= 3 && !won {
            won = true;
            print("win: all 3 pickups collected at frame ", f);
        }
        profiler::end("scene");

        // 10. The flashlight: the action toggles it (windowed); the
        //     headless script flips it twice (off at frame 150, on at
        //     frame 300 — both directions + the light path under CI,
        //     and the golden frame carries the flashlight's pool).
        //     The light rides the camera. (M6-T9: the whole section is
        //     session-gated — the at-rest scene keeps its lights.)
        if playing {
            input::when_pressed("flashlight") {
                flash_on = !flash_on;
                var lt, lok = scene::light_get(lvl.flash);
                if lok {
                    lt.intensity = if flash_on { FLASH_INT } else { 0.0 };
                    scene::light_set(lvl.flash, lt);
                }
            };
            if headless && (f == 150 || f == 300) {
                flash_on = !flash_on;
                var lt, lok = scene::light_get(lvl.flash);
                if lok {
                    lt.intensity = if flash_on { FLASH_INT } else { 0.0 };
                    scene::light_set(lvl.flash, lt);
                }
            }
            var ft = scene::Transform { .. };
            ft.pos = cam.pos;
            scene::transform_set(lvl.flash, ft);
        }

        // 11. The time services (the skeleton's two-liners): the pause
        //     toggle freezes game time (dt exactly 0); the slow-mo
        //     hook holds quarter speed while pressed.
        input::when_pressed("pause") {
            if editor_mode {
                // M6-T9: the play UI owns the pause in editor mode —
                // the session state follows the engine's pause.
                editor::play_toggle_pause();
            } else {
                if engine::is_paused() { engine::unpause(); }
                else { engine::pause(); }
            }
        };
        let sm, sm_ok = input::action_state("slowmo");
        if sm_ok {
            engine::set_time_scale(if sm.held { SLOW_SCALE } else { 1.0 });
        }

        // 12. The draw: the flat-color boxes under the sun + the
        //     flashlight (light_list_build culls + packs the Light
        //     entities every frame — the flashlight moved). Editor mode
        //     skips this — the scene goes through the viewport's
        //     offscreen chain (12b) instead.
        if rendered && !editor_mode {
            let idx = engine::frame_image_index();
            if idx >= 0 && idx < fbh.len {
                var fb = render::Framebuffer {
                    handle: fbh[idx as i32], error: [],
                };
                profiler::begin("render");
                render::begin_pass(sc, rp, fb, 0, 0, sc.width as u32,
                                   sc.height as u32, 0.0, 0.0, 0.0, 1.0);
                render::pipeline_new_frame(pipe);
                let view = camera::view(cam);
                let proj = camera::projection(cam,
                              (sw as f64) / (sh as f64));
                let vp = mul(proj, view);
                let vf = mat4_f32(view);
                let pf = mat4_f32(proj);
                var k: i64 = 0;
                while k < 16 {
                    frame48[k] = vf[k];
                    frame48[k + 16] = pf[k];
                    k += 1;
                }
                frame48[40] = cam.pos.x as f32;
                frame48[41] = cam.pos.y as f32;
                frame48[42] = cam.pos.z as f32;
                let lights = scene::light_list_build(vp, LIGHT_BUDGET);
                draw_body(sc, pipe, cube_mesh.handle, lvl.floor, FLOOR_HALF,
                          mat_floor, frame48, tex5, samp5, lights);
                draw_body(sc, pipe, cube_mesh.handle, lvl.wall_n, WALLN_HALF,
                          mat_wall, frame48, tex5, samp5, lights);
                draw_body(sc, pipe, cube_mesh.handle, lvl.wall_w, WALLW_HALF,
                          mat_wall, frame48, tex5, samp5, lights);
                draw_body(sc, pipe, cube_mesh.handle, lvl.ped, PED_HALF,
                          mat_ped, frame48, tex5, samp5, lights);
                draw_body(sc, pipe, cube_mesh.handle, lvl.post, POST_HALF,
                          mat_post, frame48, tex5, samp5, lights);
                draw_body(sc, pipe, cube_mesh.handle, lvl.stopper,
                          STOPPER_HALF, mat_stop, frame48, tex5, samp5, lights);
                draw_body(sc, pipe, cube_mesh.handle, lvl.plank, PLANK_HALF,
                          mat_plank, frame48, tex5, samp5, lights);
                draw_body(sc, pipe, cube_mesh.handle, lvl.marble,
                          vec3<f64> { MARBLE_R, MARBLE_R, MARBLE_R },
                          mat_ball, frame48, tex5, samp5, lights);
                let orb_half = vec3<f64> { 0.13, 0.13, 0.13 };
                draw_body(sc, pipe, cube_mesh.handle, lvl.orb1, orb_half,
                          mat_orb, frame48, tex5, samp5, lights);
                draw_body(sc, pipe, cube_mesh.handle, lvl.orb2, orb_half,
                          mat_orb, frame48, tex5, samp5, lights);
                draw_body(sc, pipe, cube_mesh.handle, lvl.orb3, orb_half,
                          mat_orb, frame48, tex5, samp5, lights);
                render::end_pass(sc);
                profiler::end("render");
                render::readback_record(rb, sc, idx as i32);
            }
        }
        // 12b. The editor draw (M6-T3): the editor camera's navigation
        //      (R-EDIT-2 — focus follows the window's mouse capture, the
        //      game's click/Esc toggle; WASD + the mouse deltas fly the
        //      free-fly camera while captured), then the scene through
        //      the viewport's offscreen chain and the shell overlay over
        //      the swapchain (the Viewport panel's image command carries
        //      the LDR handle as its texture ID — the per-command binding
        //      below; 0 = the font atlas).
        if editor_mode && rendered {
            vpcam.focused = st.captured;
            editor::viewport_update(vpcam, cam, inp, nav_dt);
            let eidx = engine::frame_image_index();
            if eidx >= 0 && eidx < fbh_ui.len {
                // The view source (R-CAM-4): the editor camera, or the
                // scene camera when the toggle is on (viewport_update's
                // rule; the frame block carries the same split
                // view/projection the scene pass rasterizes with).
                let src = if vpcam.use_scene_cam { cam } else { vpcam.cam };
                let view = camera::view(src);
                let proj = camera::projection(src, (sw as f64) / (sh as f64));
                let vpf = mat4_f32(view);
                let ppf = mat4_f32(proj);
                var k: i64 = 0;
                while k < 16 {
                    frame48[k] = vpf[k];
                    frame48[k + 16] = ppf[k];
                    k += 1;
                }
                frame48[40] = src.pos.x as f32;
                frame48[41] = src.pos.y as f32;
                frame48[42] = src.pos.z as f32;
                let vpm = mul(proj, view);
                let vlights = scene::light_list_build(vpm, LIGHT_BUDGET);
                // --- M6-T8: the material preview — the panel's edited
                // material on the sphere -> the preview chain -> the
                // panel's image (Shell.mat_preview_tex). Before the
                // shell frame: the UI's edits this frame land in the
                // preview the next frame (the browser listing's
                // one-frame-stale precedent). A failed chain/sphere
                // build (or a hidden panel) zeroes the texture — the
                // panel skips the image. ---
                if shell.show_materials != 0 && pv.ok
                        && pv_sphere.handle != 0 {
                    var rp_ps = editor::viewport_rp_scene(pv);
                    var fb_ps = editor::viewport_fb_scene(pv);
                    var p_ps = editor::viewport_pipe_scene(pv);
                    render::begin_pass(sc, rp_ps, fb_ps, 0, 0,
                          MAT_PREVIEW_PX as u32, MAT_PREVIEW_PX as u32,
                          0.02, 0.02, 0.03, 1.0);
                    render::pipeline_new_frame(p_ps);
                    editor::mat_preview_draw(sc, p_ps, pv_sphere.handle,
                          shell.mat, pframe, pworld, vlights);
                    render::end_pass(sc);
                    render::barrier_color_read(sc, pv.hdr);
                    var rp_pl = editor::viewport_rp_ldr(pv);
                    var fb_pl = editor::viewport_fb_ldr(pv);
                    var p_pl = editor::viewport_pipe_tonemap(pv);
                    var ptone:  f32[4]   = [1.0, 0.0, 0.0, 0.0];
                    var ptex1:  u64[>..] = [pv.hdr];
                    var psamp1: u64[>..] = [pv.post_samp];
                    render::begin_pass(sc, rp_pl, fb_pl, 0, 0,
                          MAT_PREVIEW_PX as u32, MAT_PREVIEW_PX as u32,
                          0.0, 0.0, 0.0, 1.0);
                    render::pipeline_new_frame(p_pl);
                    render::draw_post(sc, p_pl, ptone, ptex1, psamp1);
                    render::end_pass(sc);
                    render::barrier_color_read(sc, pv.ldr);
                    shell.mat_preview_tex = pv.ldr as i64;
                } else {
                    shell.mat_preview_tex = 0;
                }
                // --- M6-T15: the animation preview — advance the
                // panel's playback, then pose -> bone palette -> the
                // skin pipeline -> the second offscreen chain -> the
                // panel's image (Shell.anim_preview_tex). Same
                // one-frame-stale precedent as the material preview
                // (the UI's edits this frame land in the preview the
                // next frame). A hidden panel, a failed rig, or a
                // failed palette zeroes the texture — the panel skips
                // the image. ---
                if shell.show_anim != 0 && apv.ok
                        && pipe_skin.handle != 0
                        && anim_mesh.handle != 0 && shell.anim_pb != 0
                        && anim::playback_valid(shell.anim_pb) {
                    anim::playback_advance(shell.anim_pb, dt as f32);
                    let pose = anim::playback_pose(shell.anim_pb);
                    if anim::skeleton_palette(askel, pose, apal) {
                        // White albedo, metallic 0, roughness 1
                        // (03_anim's preview material).
                        var amat: f32[16] = [1.0, 1.0, 1.0, 1.0,
                                             0.0, 1.0,
                                             0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
                                             1.0, 1.0, 0.0, 0.0];
                        var atex5:  u64[>..] = [0, 0, 0, 0, 0];
                        var asamp5: u64[>..] = [0, 0, 0, 0, 0];
                        var rp_as = editor::viewport_rp_scene(apv);
                        var fb_as = editor::viewport_fb_scene(apv);
                        render::begin_pass(sc, rp_as, fb_as, 0, 0,
                              ANIM_PREVIEW_PX as u32,
                              ANIM_PREVIEW_PX as u32,
                              0.02, 0.02, 0.03, 1.0);
                        render::pipeline_new_frame(pipe_skin);
                        render::draw_mesh(sc, pipe_skin, anim_mesh.handle,
                                          amat, aframe, atex5, asamp5,
                                          aworld, apal);
                        render::end_pass(sc);
                        render::barrier_color_read(sc, apv.hdr);
                        var rp_al = editor::viewport_rp_ldr(apv);
                        var fb_al = editor::viewport_fb_ldr(apv);
                        var p_al = editor::viewport_pipe_tonemap(apv);
                        var ptone_a: f32[4]   = [1.0, 0.0, 0.0, 0.0];
                        var ptex_a:  u64[>..] = [apv.hdr];
                        var psamp_a: u64[>..] = [apv.post_samp];
                        render::begin_pass(sc, rp_al, fb_al, 0, 0,
                              ANIM_PREVIEW_PX as u32,
                              ANIM_PREVIEW_PX as u32,
                              0.0, 0.0, 0.0, 1.0);
                        render::pipeline_new_frame(p_al);
                        render::draw_post(sc, p_al, ptone_a, ptex_a,
                                          psamp_a);
                        render::end_pass(sc);
                        render::barrier_color_read(sc, apv.ldr);
                        shell.anim_preview_tex = apv.ldr as i64;
                    } else {
                        shell.anim_preview_tex = 0;
                    }
                } else {
                    shell.anim_preview_tex = 0;
                }
                // --- M6-T4's picking/selection: the per-frame pick
                // table, the deferred click (the event loop's hit-test
                // result), the hover pick, and the drag apply. The
                // camera here is the CURRENT frame's src (the event
                // loop's hit-test ran one frame stale — invisible). ---
                pick_entries = build_pick_table(lvl);
                if ed_action != 0 {
                    if ed_action == 2 {
                        // The handle drag: snapshot the live transform
                        // at the grab (the drag's drift-free base).
                        let lt, lok = scene::transform_get(ed_action_ent);
                        if lok {
                            sel.entity = ed_action_ent;
                            // M6-T5: the lock toggle refuses the drag
                            // (the selection + gizmo still show).
                            if !scene::editor_locked(ed_action_ent) {
                                editor::gizmo_drag_begin(sel.drag, lt,
                                              ed_action_handle, click_x / density,
                                              click_y / density);
                                drag_entity = ed_action_ent;
                            }
                        }
                    } else if ed_action == 3 {
                        // M6-T6: the Ctrl+Click toggle (multi-select).
                        editor::sel_toggle(sel, ed_action_ent);
                    } else {
                        editor::sel_select(sel, ed_action_ent);
                    }
                    ed_action = 0;
                    ed_action_ent = 0;
                    ed_action_handle = -1;
                }
                if !st.captured && cur_valid && shell.vp_w > 0.0 {
                    let rx = cur_x - shell.vp_x;
                    let ry = cur_y - shell.vp_y;
                    if rx >= 0.0 && ry >= 0.0
                            && rx < shell.vp_w
                            && ry < shell.vp_h {
                        // The cursor onto the swapchain-sized image
                        // (the panel displays it scaled).
                        sel.hover = editor::pick_at(pick_entries,
                            editor::screen_ray(src,
                                rx * (sw as f64 / shell.vp_w),
                                ry * (sh as f64 / shell.vp_h),
                                sw as f64, sh as f64));
                    } else {
                        sel.hover = scene::ENTITY_NONE;
                    }
                } else {
                    sel.hover = scene::ENTITY_NONE;
                }
                if left_down && sel.drag.active && drag_entity == sel.entity && !st.captured
                        && !scene::editor_locked(sel.entity) {
                    // The drag's transform: the pure function of the
                    // grab + the current cursor — written through
                    // transform_set (the snapshot base keeps it
                    // drift-free; the release ends the drag).
                    var nt_t, _ = scene::transform_get(sel.entity);
                    if sel.mode == editor::GIZMO_ROTATE {
                        let _, angle = editor::orbit_nearest(shell, sel.drag.handle,
                                          cur_x - shell.vp_x, cur_y - shell.vp_y);
                        nt_t.pos = sel.drag.start_pos;
                        nt_t.scale = sel.drag.start_scale;
                        nt_t.rot = editor::orbit_rotate(sel.drag.start_rot,
                                       angle - orbit_start, sel.drag.handle, sel.snap);
                    } else {
                        let nt = editor::gizmo_drag_apply(sel.drag, sel.mode,
                                      src, cur_x / density, cur_y / density, sel.snap,
                                      editor::GIZMO_PX_SCALE);
                        nt_t.pos = nt.pos;
                        nt_t.rot = nt.rot;
                        nt_t.scale = nt.scale;
                    }
                    scene::transform_set(sel.entity, nt_t);
                    // M6-T9: the drag is a play-session edit (the
                    // stop prompt's gate).
                    editor::play_mark_edit();
                }
                // 1. The scene -> the viewport's HDR target (the same
                //    bodies + materials as the non-editor draw — the
                //    viewport's own scene pipeline against the
                //    offscreen pass; the barrier lands the write -> read
                //    dependency for the tonemap).
                var rp_s = editor::viewport_rp_scene(vg);
                var fb_s = editor::viewport_fb_scene(vg);
                var p_s = editor::viewport_pipe_scene(vg);
                profiler::begin("render");
                render::begin_pass(sc, rp_s, fb_s, 0, 0, sw as u32,
                               sh as u32, 0.02, 0.02, 0.03, 1.0);
                render::pipeline_new_frame(p_s);
                draw_body_v(sc, p_s, cube_mesh.handle, lvl.floor, FLOOR_HALF,
                          mat_floor, frame48, tex5, samp5, vlights);
                draw_body_v(sc, p_s, cube_mesh.handle, lvl.wall_n, WALLN_HALF,
                          mat_wall, frame48, tex5, samp5, vlights);
                draw_body_v(sc, p_s, cube_mesh.handle, lvl.wall_w, WALLW_HALF,
                          mat_wall, frame48, tex5, samp5, vlights);
                draw_body_v(sc, p_s, cube_mesh.handle, lvl.ped, PED_HALF,
                          mat_ped, frame48, tex5, samp5, vlights);
                draw_body_v(sc, p_s, cube_mesh.handle, lvl.post, POST_HALF,
                          mat_post, frame48, tex5, samp5, vlights);
                draw_body_v(sc, p_s, cube_mesh.handle, lvl.stopper,
                          STOPPER_HALF, mat_stop, frame48, tex5, samp5,
                          vlights);
                draw_body_v(sc, p_s, cube_mesh.handle, lvl.plank, PLANK_HALF,
                          mat_plank, frame48, tex5, samp5, vlights);
                draw_body_v(sc, p_s, cube_mesh.handle, lvl.marble,
                          vec3<f64> { MARBLE_R, MARBLE_R, MARBLE_R },
                          mat_ball, frame48, tex5, samp5, vlights);
                let orb_half = vec3<f64> { 0.13, 0.13, 0.13 };
                draw_body_v(sc, p_s, cube_mesh.handle, lvl.orb1, orb_half,
                          mat_orb, frame48, tex5, samp5, vlights);
                draw_body_v(sc, p_s, cube_mesh.handle, lvl.orb2, orb_half,
                          mat_orb, frame48, tex5, samp5, vlights);
                draw_body_v(sc, p_s, cube_mesh.handle, lvl.orb3, orb_half,
                          mat_orb, frame48, tex5, samp5, vlights);
                // The grid (the viewport's config): line segments on the
                // XZ plane, lifted 1 cm above the floor's top face.
                if vpcam.show_grid && grid_mesh.handle != 0 {
                    render::draw_mesh_ex(sc, p_s, grid_mesh.handle,
                                  render::DRAW_LINES, mat_grid, frame48,
                                  tex5, samp5, wgrid, vlights);
                }
                // --- M6-T4's overlays: the selection outline (orange),
                // the hover highlight (gray), the gizmo at the selected
                // entity's bounds' center (line draws through the scene
                // pipeline — the grid's path; a failed mesh build leaves
                // the handles at 0 and skips them). ---
                shell.handle_scale = 0.0;
                if gizmo_meshes.box.handle != 0 {
                    if sel.entity != scene::ENTITY_NONE {
                        let ab, aok = pick_aabb(pick_entries, sel.entity);
                        if aok {
                            editor::outline_draw(sc, p_s,
                                          gizmo_meshes.box.handle, ab,
                                          true, frame48, tex5, samp5,
                                          vlights);
                            let center = geometry::aabb_center(ab);
                            let arm = ed_arm_size(src, center, shell.vp_h, density);
                            shell.handle_mode = sel.mode;
                            shell.handle_scale = density as f32;
                            if sel.mode == editor::GIZMO_ROTATE {
                                // Freeze the grab basis until release so the ring
                                // cannot turn out from under the pointer.
                                if !sel.drag.active {
                                    let wt, valid = scene::world_transform_get(sel.entity);
                                    if !valid || !editor::orbit_project(shell, vpm, wt.matrix,
                                                body_half(lvl, sel.entity), density) {
                                        shell.handle_scale = 0.0;
                                    }
                                }
                            } else {
                                var handle: i32 = 0;
                                while handle <= editor::GIZMO_HANDLE_CENTER {
                                    let anchor = editor::gizmo_handle_pos(handle, center, arm);
                                    let hx, hy, front = editor::world_to_px(vpm, anchor, 1.0, 1.0);
                                    if !front { shell.handle_scale = 0.0; break; }
                                    shell.handle_points[2 * handle] = hx as f32;
                                    shell.handle_points[2 * handle + 1] = hy as f32;
                                    handle += 1;
                                }
                                editor::gizmo_draw(sc, p_s, gizmo_meshes,
                                              center, sel.mode, arm,
                                              frame48, tex5, samp5, vlights);
                            }
                        }
                    }
                    if sel.hover != scene::ENTITY_NONE
                            && sel.hover != sel.entity {
                        let hb, hok = pick_aabb(pick_entries, sel.hover);
                        if hok {
                            editor::outline_draw(sc, p_s,
                                          gizmo_meshes.box.handle, hb,
                                          false, frame48, tex5, samp5,
                                          vlights);
                        }
                    }
                }
                // --- M6-T10's physics debug overlay (R-EDIT-9): the
                // editor's Physics panel toggles the cvar; the call is
                // a no-op while it's off (debug_draw's own gate — the
                // non-editor golden path never sets it, so the hash is
                // untouched). After the bodies + the selection overlay
                // (the same pass, the same frame's interpolated render
                // poses — the wireframes line up with the meshes). ---
                if physics::debug_draw(sc, p_s, d.handle, world, mat_dbg,
                                       frame48, tex5, samp5, vlights) != 0 {
                    print("FATAL: debug_draw: ", render::last_error());
                    engine::shutdown();
                    exit(1);
                }
                render::end_pass(sc);
                render::barrier_color_read(sc, vg.hdr);
                // 2. The tonemap -> the LDR target (exposure 1, ACES —
                //    the chain 60_viewport pins).
                var rp_l = editor::viewport_rp_ldr(vg);
                var fb_l = editor::viewport_fb_ldr(vg);
                var p_t = editor::viewport_pipe_tonemap(vg);
                var tframe: f32[4]   = [1.0, 0.0, 0.0, 0.0];
                var tex1:   u64[>..] = [vg.hdr];
                var samp1:  u64[>..] = [vg.post_samp];
                render::begin_pass(sc, rp_l, fb_l, 0, 0, sw as u32,
                               sh as u32, 0.0, 0.0, 0.0, 1.0);
                render::pipeline_new_frame(p_t);
                render::draw_post(sc, p_t, tframe, tex1, samp1);
                render::end_pass(sc);
                render::barrier_color_read(sc, vg.ldr);
                // 3. The shell overlay -> the swapchain.
                var fbp = render::Framebuffer {
                    handle: fbh_ui[eidx as i32], error: [],
                };
                render::begin_pass(sc, rp_ui, fbp, 0, 0, sc.width as u32,
                               sc.height as u32, 0.05, 0.05, 0.06, 1.0);
                profiler::begin("imgui");
                if editor::shell_frame(shell, sel, ec, sc.width, sc.height,
                       dt as f32, ui_events) == imgui::ERR_OK {
                    render::pipeline_new_frame(pipe_ui);
                    let ncmds = imgui::draw_cmd_count(ec);
                    var kc: i64 = 0;
                    while kc < ncmds {
                        var cmd = imgui::DrawCmdInfo { vbytes: 0,
                                       ibytes: 0, clip_x: 0, clip_y: 0,
                                       clip_w: 0, clip_h: 0 };
                        if imgui::draw_cmd_fetch(ec, kc as i32, cmd)
                                != imgui::ERR_OK { break; }
                        // The per-command texture rule (M6-T3): 0 = the
                        // font atlas; nonzero = the command's custom
                        // texture (the viewport's LDR image — sampled
                        // with the post sampler: pixel-center sampling
                        // of a post target is exact).
                        let tid = imgui::draw_cmd_tex_id();
                        var btex = atlas.handle;
                        var bsamp = atlas_samp;
                        if tid != 0 {
                            btex = tid as u64;
                            bsamp = vg.post_samp;
                        }
                        if render::imgui_draw(sc, pipe_ui,
                              imgui::draw_cmd_verts(),
                              imgui::draw_cmd_indices(), btex, bsamp,
                              cmd.clip_x, cmd.clip_y, cmd.clip_w,
                              cmd.clip_h, sc.width, sc.height) != 0 {
                            print("FATAL: imgui_draw cmd ", kc, ": ",
                                  render::last_error());
                            engine::shutdown();
                            exit(1);
                        }
                        kc += 1;
                    }
                }
                profiler::end("imgui");
                render::end_pass(sc);
                profiler::end("render");
                render::readback_record(rb, sc, eidx as i32);
            }
        }
        // 13. The profiler (M6-T11, R-EDIT-10): sample this frame into
        //     the rings — the frame time (the unscaled clock), the GPU
        //     frame time (the timestamp pair; -1 = n/a) and the draw
        //     counters (reset at the frame's top). The editor's Stats
        //     panel reads the rings; --stats prints a line headless.
        var pst = default<render::RenderStats>();
        render::stats_get(pst);
        profiler::record(engine::unscaled_dt() * 1000.0,
                         render::gpu_frame_ns(sc) as f64 / 1000000.0,
                         pst.draw_calls, pst.triangles);
        if !editor_mode && stats_cli && engine::frame_count() % 60 == 0 {
            print("stats: f", str(engine::frame_count()),
                  " cpu_us ", str((profiler::last_frame_ms() * 1000.0) as i64),
                  " gpu_ns ", str(render::gpu_frame_ns(sc)),
                  " draws ", str(pst.draw_calls),
                  " tris ", str(pst.triangles));
        }
        if trace {
            let pt, pok = scene::transform_get(lvl.plank);
            let mt, mok = scene::transform_get(lvl.marble);
            let feet = physics::character_get_position(world, ph.ch);
            print("TRACE ", f, " ", dir.phase, " ", score, " ",
                  if won { 1 } else { 0 }, " ",
                  feet.x, " ", feet.y, " ", feet.z, " ",
                  if mok { mt.pos.x } else { 0.0 }, " ",
                  if mok { mt.pos.y } else { 0.0 }, " ",
                  if mok { mt.pos.z } else { 0.0 }, " ",
                  if mok { mt.rot.x } else { 0.0 }, " ",
                  if mok { mt.rot.y } else { 0.0 }, " ",
                  if mok { mt.rot.z } else { 0.0 }, " ",
                  if mok { mt.rot.w } else { 0.0 }, " ",
                  if pok { pt.pos.x } else { 0.0 }, " ",
                  if pok { pt.pos.y } else { 0.0 }, " ",
                  if pok { pt.pos.z } else { 0.0 }, " ",
                  if pok { pt.rot.x } else { 0.0 }, " ",
                  if pok { pt.rot.y } else { 0.0 }, " ",
                  if pok { pt.rot.z } else { 0.0 }, " ",
                  if pok { pt.rot.w } else { 0.0 });
        }
        f = f + 1;
    } };

    // --- summary + teardown ------------------------------------------------------------
    print("05_game: ", engine::frame_count(), " frames · ", total_steps,
          " sim steps · ", lvl.count, " entities · score ", score,
          "/3 · ", if won { "WON" } else { "not won" });
    if total_dt > 0.0 {
        print("avg fps: ", (engine::frame_count()) / total_dt,
              " (informational)");
    }

    // The validation gate (the CI validation-clean run).
    if cfg.validation && rendered {
        let verr = render::validation_errors(d) as i64;
        let delta = verr - verr0;
        if delta > 0 {
            print("FATAL: ", delta, " Vulkan validation error(s) during render");
            engine::shutdown();
            exit(1);
        }
        print("validation clean (0 errors during render; ",
              verr0, " ICD-noise baselined)");
    }

    // The teardown wait: the loop's LAST iteration still submitted a
    // frame — pump() sets `closed`, but that iteration runs to
    // completion (acquire -> draw -> readback_record -> submit ->
    // present) before the loop exits — so at this point the GPU may
    // still be executing it: drawing AND copying into the readback
    // staging buffer. Every destroy below touches objects that
    // in-flight work references (the readback's unmap+free is the
    // sharp one: a GPU copy writing into freed memory — a driver hang
    // / TDR on the Windows AMD stack; the rest are in-use destroys).
    // wait_idle lands everything first; engine::shutdown's swapchain
    // destroy waits again (a no-op by then). Headless never hits the
    // race visibly (the CPU rasterizer lands the work instantly), but
    // the wait is correct there too.
    if rendered {
        if render::wait_idle(sc, TIMEOUT) != 0 {
            print("WARN: teardown wait_idle: ", render::last_error(),
                  " — destroying with work possibly in flight");
        }
    }

    // The editor teardown (after the wait_idle above — the viewport's
    // targets may still be in flight): the offscreen chain, the
    // material preview chain + sphere (M6-T8), the animation preview
    // chain + rig (M6-T15), the overlay pass + framebuffers, the atlas
    // + its sampler, the imgui context; then the grid mesh (handle 0 —
    // the no-device failure path — is skipped).
    if editor_mode {
        editor::viewport_gpu_destroy(vg);
        // M6-T8: the material preview chain + sphere (the chain's
        // destroy is zero-guarded — a failed build tears down cleanly).
        editor::viewport_gpu_destroy(pv);
        if pv_sphere.handle != 0 { assets::mesh_destroy(pv_sphere); }
        // M6-T15: the animation preview chain + skin pipeline +
        // skinned mesh + the rig's document + the panel's state
        // machine (the skeleton/clip arenas live for the process —
        // they have no delete API).
        editor::viewport_gpu_destroy(apv);
        if pipe_skin.handle != 0 { render::pipeline_destroy(pipe_skin); }
        if anim_mesh.handle != 0 { assets::mesh_destroy(anim_mesh); }
        if amac != 0 { anim::machine_delete(amac); }
        if adoc.handle != 0 { assets::gltf_destroy(adoc); }
        editor::gizmo_meshes_destroy(gizmo_meshes);
        drop_frames(fbh_ui);
        render::pipeline_destroy(pipe_ui);
        render::render_pass_destroy(rp_ui);
        if atlas_samp != 0 { assets::sampler_destroy(atlas_samp); }
        if atlas.handle != 0 { assets::texture_destroy(atlas); }
        imgui::context_destroy(ec);
    }
    if grid_mesh.handle != 0 { assets::mesh_destroy(grid_mesh); }

    physics::world_destroy(world);
    render::readback_destroy(rb);
    drop_frames(fbh);
    if cube_mesh.handle != 0 { assets::mesh_destroy(cube_mesh); }
    render::pipeline_destroy(pipe);
    render::render_pass_destroy(rp);
    engine::shutdown();
    input::reset(); // module state fresh for the next cycle
    print("05_game ok");
}
