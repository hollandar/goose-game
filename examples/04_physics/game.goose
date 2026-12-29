// M4 demo (M4-T10, the M4 exit criterion): the physics playground —
// a dynamic crate stack, a pushable box, a hinged plank and a
// first-person character that walks the scene, over the M4 physics
// stack (Jolt through the eng_jolt shim: bodies, constraints, the
// CharacterVirtual controller behind camera::fp_bind_physics).
//
// The determinism gate (PLAN M4-T10's test criteria — "run 600 fixed
// steps from seed -> state hash matches golden"): the scene is
// seed-free (no RNG anywhere — the initial state is the seed) and the
// whole run is a pure function of the frame number:
//
//   * the sim steps at a FIXED 1/60 (the render loop's real dt drives
//     nothing but the informational fps — 03_anim's shape),
//   * the character's input is SCRIPTED by frame count (frames 0..599:
//     settle -> walk into the pushable box and shove it -> turn ->
//     walk back -> jump -> strafe -> settle; the script never touches
//     the crate stack or the plank's swing),
//   * at frame 600 — exactly 600 steps in — the demo hashes the state
//     (the five dynamic bodies' synced Transforms + the character's
//     feet, FNV-1a over little-endian f64 bytes) and prints one
//     PHYS_HASH line; CI compares it against
//     examples/04_physics/golden_hash_linux.txt (tools/verify_physics_golden).
//
// Jolt's determinism contract (its Docs/Architecture.md, "Deterministic
// Simulation"): the same binary code + the same API call order — AMD
// vs Intel does not matter, and the job-thread count (auto-detected,
// so machine-dependent) is not a factor. The build is x86-64 baseline
// (no -march=native, no fast-math; Jolt's SIMD is compile-time SSE2),
// and the sim path's transcendentals are pinned via the detmath shim
// (ADR-13, M8-T1 — host libm's IFUNC dispatch was the c16efdaf/5204eb
// lottery's root cause), so the golden hash is host-independent by
// construction.
//
// Windowed runs: WASD + mouse-look (click or Esc to capture), Space
// jump, Shift sprint, C crouch — any movement key or click hands
// control from the script to the player; R rebuilds the scene; F3
// toggles the M4-T9 debug overlay (wireframes + contacts + constraint
// anchors). Headless runs (CI): no events ever arrive, the script runs
// to frame 600, the hash prints, the run caps at FRAME_CAP and saves
// golden.ppm (the frame-600 state — the verifier checks it
// structurally; the hash is the gate).
//
// The scene (all boxes; the floor's top face is y = 0):
//
//   floor      static 16x0.5x16 slab centered (0, -0.25, 0)
//   crates x3  dynamic 0.8^3, stacked at (3, 0.4/1.2/2.0, -2)
//   push box   dynamic 1.0^3, mass 25, at (0, 0.5, 1.5) — dead ahead
//              of the spawn; the character shoves it with a game-side
//              impulse policy (Jolt's CharacterVirtual collides with
//              dynamic bodies as an obstacle but never pushes them —
//              it is outside the solver)
//   plank      dynamic 1.8x0.16x0.24, hinged to the post at
//              (-3, 2.35, -3) about +Z — an undamped pendulum (no
//              damping in the RigidBody description), swinging in the
//              X-Y plane, its tip reach clearing the floor (y >= 0.55)
//   post       static 0.3x2.2x0.3 at (-3, 1.1, -4) — the hinge's
//              body1; the hinge point sits 1 m in front of it (the
//              194 fixture's pattern: a constraint may anchor outside
//              body1's volume)
//   bracket    static arm from the post's top to the hinge point
//              (static-vs-static never collides; the plank's swing
//              plane clears it in z by 0.08)
//
// Draw budget: the overlay's per-body wireframes + per-contact-point
// crosses + the anchor/axis lines share the scene pipeline's per-frame
// draw-set budget with the solid draws — the demo tracks the per-frame
// peak and prints it (the C-side refusal is a clean error; the peak
// line makes any budget squeeze visible in the log).
import engine from "../..";
import engine.render;
import engine.assets;
import engine.scene;
import engine.physics;
import engine.camera;
import quat;    // compose — the per-body world matrices
import vec;     // vec3<f64> / vec4<f64>
import binary;  // write_f64le — the byte-exact state hash
import math;    // sqrt

// --- constants -------------------------------------------------------------------

const FIXED_DT:   f64 = 1.0 / 60.0;  // the sim's step (the determinism)
const FRAME_CAP:  u64 = 601;         // headless runs cap here (1-based)
const HASH_FRAME: i64 = 600;         // the hash fires here (600 steps in)
const TIMEOUT:    i64 = 1000000000;
// PI comes from the math stdlib (imported above, with sqrt).

// The character spawn (the FEET — character_create's convention) and
// the eye height the camera rides above them.
const SPAWN: vec3<f64> = vec3<f64> { 0.0, 0.0, 5.0 };
const EYE:   f64       = 1.6;

// The scene's fixed layout (the header's diagram, in numbers).
const CRATE_POS:   f64[3][3] = [
    [3.0, 0.4, -2.0], [3.0, 1.2, -2.0], [3.0, 2.0, -2.0],
];
const CRATE_HALF:  vec3<f64> = vec3<f64> { 0.4, 0.4, 0.4 };
const PUSH_POS:    vec3<f64> = vec3<f64> { 0.0, 0.5, 1.5 };
const PUSH_HALF:   vec3<f64> = vec3<f64> { 0.5, 0.5, 0.5 };
const PLANK_COM:   vec3<f64> = vec3<f64> { -2.1, 2.35, -3.0 };
const PLANK_HALF:  vec3<f64> = vec3<f64> { 0.9, 0.08, 0.12 };
const HINGE_PT:    vec3<f64> = vec3<f64> { -3.0, 2.35, -3.0 };
const HINGE_AXIS:  vec3<f64> = vec3<f64> { 0.0, 0.0, 1.0 };
const POST_POS:    vec3<f64> = vec3<f64> { -3.0, 1.1, -4.0 };
const POST_HALF:   vec3<f64> = vec3<f64> { 0.15, 1.1, 0.15 };
const BRACKET_POS: vec3<f64> = vec3<f64> { -3.0, 2.28, -3.6 };
const BRACKET_HALF: vec3<f64> = vec3<f64> { 0.08, 0.08, 0.4 };
const FLOOR_POS:   vec3<f64> = vec3<f64> { 0.0, -0.25, 0.0 };
const FLOOR_HALF:  vec3<f64> = vec3<f64> { 8.0, 0.25, 8.0 };

// GLFW codes (01_scene's direct-wiring pattern — the M5 action layer
// owns the real mapping).
const KEY_W:      i32 = 87;
const KEY_A:      i32 = 65;
const KEY_S:      i32 = 83;
const KEY_D:      i32 = 68;
const KEY_R:      i32 = 82;
const KEY_SPACE:  i32 = 32;
const KEY_LSHIFT: i32 = 340;
const KEY_C:      i32 = 67;
const KEY_ESCAPE: i32 = 256;
const KEY_F3:     i32 = 292;
const KEY_MAX:    i32 = 512;
const GLFW_PRESS: i32 = 1;
const MOUSE_LEFT: i32 = 0;

// --- helpers ---------------------------------------------------------------------

/// Column-major f32 matrix (194's): the layout every uniform block here
/// uses.
/// Example:
///     let vf = mat4_f32(camera::view(cam));
fn mat4_f32(m: vec4<f64>[4]) -> f32[16] {
    return [m[0].x as f32, m[0].y as f32, m[0].z as f32, m[0].w as f32,
            m[1].x as f32, m[1].y as f32, m[1].z as f32, m[1].w as f32,
            m[2].x as f32, m[2].y as f32, m[2].z as f32, m[2].w as f32,
            m[3].x as f32, m[3].y as f32, m[3].z as f32, m[3].w as f32];
}

/// FNV-1a 64 over bytes (110_scene's): the state hash.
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
///     print("PHYS_HASH ", hex16(state_hash(world, dyn, ch)));
fn hex16(v: u64) -> u8[>..] {
    var out: u8[>..] = [];
    var i: i64 = 15;
    while i >= 0 {
        let sh = (i * 4) as u64;
        out.push(hex_digit((v >> sh) & 15));
        i -= 1;
    }
    return out;
}

/// The state hash: the dynamic bodies' synced Transforms (position +
/// rotation, in build order) + the character's feet, FNV-1a over
/// little-endian f64 bytes — byte-exact, so the same sim state always
/// hashes the same on this platform class (the header's note). Call
/// AFTER physics::sync (the Transforms are the render poses — what the
/// draw shows is what the hash counts).
/// Example:
///     physics::sync(world);
///     let h = state_hash(world, [c0, c1, c2, box, plank], ch);
fn state_hash(world: u64, dyn: const u32[:], ch: u64) -> u64 {
    var buf: u8[>..] = [];
    var i: i64 = 0;
    while i < dyn.len {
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
    return fnv1a(buf);
}

/// A flat-color material block (the 194/03_anim 16-float layout):
/// zero lights make the shader's output the emissive exactly (144's
/// invariant), so the emissive slot carries the body's color — the
/// playground reads as flat-shaded test geometry.
/// Example:
///     let m = mat_color(0.78, 0.47, 0.16);
fn mat_color(r: f64, g: f64, b: f64) -> f32[16] {
    return [r as f32, g as f32, b as f32, 1.0,
            0.0, 1.0,
            0.0, 0.0,
            r as f32, g as f32, b as f32, 0.0,
            1.0, 1.0, 0.0, 0.0];
}

/// The 1x1x1 cube centered at the origin: 24 verts, flat per-face
/// normals, tangent +x, zero UVs (140's — every body here draws it
/// scaled by its full extents through the world push constant).
fn cube_verts() -> f32[>..] {
    var out: f32[>..] = [];
    out.resize(24 * assets::MESH_VERTEX_FLOATS, 0.0);
    // Per face: normal + the four corners (CCW seen from outside).
    let nrm: f64[18] = [
        1.0, 0.0, 0.0, -1.0, 0.0, 0.0,
        0.0, 1.0, 0.0, 0.0, -1.0, 0.0,
        0.0, 0.0, 1.0, 0.0, 0.0, -1.0,
    ];
    let cor: f64[72] = [
        // +X
        0.5, -0.5, -0.5, 0.5, 0.5, -0.5, 0.5, 0.5, 0.5, 0.5, -0.5, 0.5,
        // -X
        -0.5, -0.5, -0.5, -0.5, -0.5, 0.5, -0.5, 0.5, 0.5, -0.5, 0.5, -0.5,
        // +Y
        -0.5, 0.5, -0.5, -0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0.5, -0.5,
        // -Y
        -0.5, -0.5, -0.5, 0.5, -0.5, -0.5, 0.5, -0.5, 0.5, -0.5, -0.5, 0.5,
        // +Z
        -0.5, -0.5, 0.5, 0.5, -0.5, 0.5, 0.5, 0.5, 0.5, -0.5, 0.5, 0.5,
        // -Z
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

// --- the scene -------------------------------------------------------------------

/// The demo's physics state: every body's entity + the dynamic ones'
/// Jolt handles (the impulse API takes handles), the hinge, the
/// character, and the hash order (the dynamic bodies, build order).
struct DemoScene {
    floor:    u32 = 0,
    crate0:   u32 = 0,
    crate1:   u32 = 0,
    crate2:   u32 = 0,
    push:     u32 = 0,
    plank:    u32 = 0,
    post:     u32 = 0,
    bracket:  u32 = 0,
    push_h:   u64 = 0,  // the push box's Jolt handle (the shove)
    hinge:    u64 = 0,
    ch:       u64 = 0,  // the CharacterVirtual handle
}

/// The dynamic bodies in hash order (build order: crates, push box,
/// plank — the statics never move, so they carry no information).
fn dyn_list(s: DemoScene) -> u32[5] {
    return [s.crate0, s.crate1, s.crate2, s.push, s.plank];
}

/// One box body: entity + Transform + RigidBody + body_add, all with
/// the 03_anim's fail-loud convention.
fn add_body(world: u64, pos: vec3<f64>, half: vec3<f64>, motion: i32,
            mass: f64, friction: f64) -> u32 {
    let e = scene::entity_new();
    if e == scene::ENTITY_NONE {
        print("FATAL: entity_new: ", scene::error_string(scene::ERR_CAPACITY));
        engine::shutdown();
        exit(1);
    }
    var t = scene::Transform { .. };
    t.pos = pos;
    scene::transform_set(e, t);
    scene::rigid_body_set(e, scene::RigidBody {
        shape:    scene::SHAPE_BOX,
        dims:     half,
        motion:   motion,
        mass:     mass,
        friction: friction });
    if physics::body_add(world, e) == 0 {
        print("FATAL: body_add refused a fixture body");
        engine::shutdown();
        exit(1);
    }
    return e;
}

/// Build (or rebuild — the R reset path re-runs it after
/// world_reset + scene::clear) the whole playground: the eight bodies,
/// the hinge, the character. The character's spawn is the FEET on the
/// floor's top face; the camera binds to it right after.
fn build_scene(world: u64) -> DemoScene {
    var s = DemoScene { .. };
    s.floor   = add_body(world, FLOOR_POS, FLOOR_HALF,
                         scene::MOTION_STATIC, -1.0, -1.0);
    s.crate0  = add_body(world, vec3<f64> { CRATE_POS[0][0], CRATE_POS[0][1], CRATE_POS[0][2] },
                         CRATE_HALF, scene::MOTION_DYNAMIC, 5.0, 0.5);
    s.crate1  = add_body(world, vec3<f64> { CRATE_POS[1][0], CRATE_POS[1][1], CRATE_POS[1][2] },
                         CRATE_HALF, scene::MOTION_DYNAMIC, 5.0, 0.5);
    s.crate2  = add_body(world, vec3<f64> { CRATE_POS[2][0], CRATE_POS[2][1], CRATE_POS[2][2] },
                         CRATE_HALF, scene::MOTION_DYNAMIC, 5.0, 0.5);
    s.push    = add_body(world, PUSH_POS, PUSH_HALF,
                         scene::MOTION_DYNAMIC, 25.0, 0.3);
    s.plank   = add_body(world, PLANK_COM, PLANK_HALF,
                         scene::MOTION_DYNAMIC, 8.0, -1.0);
    s.post    = add_body(world, POST_POS, POST_HALF,
                         scene::MOTION_STATIC, -1.0, -1.0);
    s.bracket = add_body(world, BRACKET_POS, BRACKET_HALF,
                         scene::MOTION_STATIC, -1.0, -1.0);
    s.push_h = physics::body_add(world, s.push);
    s.hinge = physics::constraint_add_hinge(world, s.post, s.plank,
                                            HINGE_PT, HINGE_AXIS);
    if s.hinge == 0 {
        print("FATAL: constraint_add_hinge refused");
        engine::shutdown();
        exit(1);
    }
    s.ch = physics::character_create(world, SPAWN,
                 quat<f64> { 0.0, 0.0, 0.0, 1.0 },
                 physics::CharacterParams { radius: 0.4, half_height: 0.6 });
    if s.ch == 0 {
        print("FATAL: character_create refused");
        engine::shutdown();
        exit(1);
    }
    return s;
}

// --- the scripted director (the CI determinism) -----------------------------------

/// One frame of scripted input + view override — a pure function of the
/// frame number (the header's timeline). The camera's yaw/pitch are
/// set directly (the script never captures the cursor — mouse-look is
/// the player's, camera::update applies it only when captured).
struct ScriptOut {
    forward: f64 = 0.0,
    right:   f64 = 0.0,
    jump:    bool = false,
    yaw:     f64 = 0.0,
}

/// The attract script (frames 0..599): settle -> walk into the push
/// box and shove it -> idle -> turn around -> walk back -> idle ->
/// jump -> settle -> strafe left/right -> turn to face the scene ->
/// settle. The path stays clear of the crate stack (x = 3) and the
/// plank's swing (z = -3): the stack is pristine at the hash frame and
/// the plank is mid-oscillation (undamped — deterministic either way).
/// Example:
///     let s = script(f);
fn script(f: i64) -> ScriptOut {
    var s = ScriptOut { .. };
    if f < 60 { return s; }                       // settle (stick-to-floor)
    if f < 150 { s.forward = 1.0; return s; }     // walk into the push box
    if f < 165 { return s; }                      // idle (the box coasts)
    if f < 180 {                                  // turn around (0 -> pi)
        s.yaw = PI * (f - 165) / 15.0;
        return s;
    }
    if f < 230 { s.forward = 1.0; s.yaw = PI; return s; }  // walk back
    if f < 300 { return s; }                      // idle
    if f < 301 { s.jump = true; return s; }       // jump (the one-frame edge)
    if f < 361 { return s; }                      // land + settle
    if f < 406 { s.right = 1.0; s.yaw = PI; return s; }   // strafe (yaw pi: -x)
    if f < 451 { s.right = -1.0; s.yaw = PI; return s; }  // strafe back
    if f < 481 {                                  // face the scene again
        s.yaw = PI - PI * (f - 451) / 30.0;
        return s;
    }
    return s;                                     // settle (481..599)
}

/// The pushable box's shove (the header's note — CharacterVirtual
/// collides with the box as an obstacle but never pushes it): while the
/// character is in contact range and moving toward the box, an impulse
/// matches the box's velocity toward the character's approach speed
/// (half-correction per step, capped at 2.5 m/s). The box's velocity
/// comes from the synced position delta (the shim has no velocity
/// getter; the delta is the solver's own bits). A pure function of the
/// synced state — the scripted CI run stays bit-deterministic.
/// Returns the box's current position (the next frame's delta base).
/// Example:
///     prev = push_box_step(world, s.ch, s.push, s.push_h, prev);
fn push_box_step(world: u64, ch: u64, box: u32, box_h: u64,
                 prev: vec3<f64>) -> vec3<f64> {
    let feet = physics::character_get_position(world, ch);
    let cv = physics::character_get_velocity(world, ch);
    let t, ok = scene::transform_get(box);
    if !ok { return prev; }
    let bp = t.pos;
    let dx = bp.x - feet.x;
    let dz = bp.z - feet.z;
    let dist2 = dx * dx + dz * dz;
    let reach = 1.2; // char radius 0.4 + box half 0.5 + margin 0.3
    if dist2 > reach * reach || dist2 < 1.0e-8 { return bp; }
    let dist = sqrt(dist2);
    let ux = dx / dist;
    let uz = dz / dist;
    let vn = cv.x * ux + cv.z * uz; // the approach speed
    if vn < 0.3 { return bp; }
    let bx = (bp.x - prev.x) / FIXED_DT;
    let bz = (bp.z - prev.z) / FIXED_DT;
    let bvn = bx * ux + bz * uz;
    var target = vn * 0.7;
    if target > 2.5 { target = 2.5; }
    if bvn >= target { return bp; }
    let imp = 25.0 * (target - bvn) * 0.5;
    physics::body_apply_impulse(world, box_h,
                                vec3<f64> { ux * imp, 0.0, uz * imp });
    return bp;
}

/// One solid draw: the entity's synced Transform -> the unit cube
/// scaled to the body's full extents through the world push constant.
fn draw_body(sc: render::Swapchain&, p: render::Pipeline&, mesh: u64,
             e: u32, half: vec3<f64>, mat: const f32[:],
             frame48: const f32[:], tex: const u64[:], samp: const u64[:],
             lights: const f32[:]) {
    let t, ok = scene::transform_get(e);
    if !ok { return; }
    let w = compose(t.pos, t.rot,
                    vec3<f64> { half.x * 2.0, half.y * 2.0, half.z * 2.0 });
    let m = mat4_f32(w);
    if render::draw_mesh(sc, p, mesh, mat, frame48, tex, samp, m,
                         lights) != 0 {
        print("FATAL: draw_mesh: ", render::last_error());
        engine::shutdown();
        exit(1);
    }
}

/// Save one golden PPM (03_anim's — the engine owns the frame
/// boundary, so the capture runs ONE FRAME LATE: frame f-1 is fully
/// submitted by iteration f's start; wait_idle lands its staging copy).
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

fn main() {
    var v: u8[>..] = [];
    engine::version(v);
    print("engine ", v, " · M4 demo: the physics playground");

    // --- config: defaults -> level file -> CLI (M0-T10's layering) ------------
    var cfg = engine::default_config();
    engine::load_config_file(cfg, "examples/04_physics/config.json");
    var cli: (const u8[:])[>..] = [];
    for a in args() { cli.push(a); }
    engine::config_apply_args(cfg, cli[..]);

    // --- init: window (or headless fallback) + device + swapchain --------------
    guard engine::init(cfg) else { print("engine init failed"); return; }
    var sc = engine::swapchain();
    var d = engine::device();
    var w = engine::window();

    // The validation baseline (03_anim's): the loader forwards ICD init
    // failures as ERROR-severity debug messages during enumeration —
    // the gate below is the DELTA over setup + the loop.
    var verr0: i64 = 0;
    if cfg.validation && d.handle != 0 {
        verr0 = render::validation_errors(d);
    }

    // --- the physics world + the scene ------------------------------------------
    let world = physics::world_create();
    if world == 0 {
        print("FATAL: physics::world_create failed");
        engine::shutdown();
        exit(1);
    }
    var s = build_scene(world);
    physics::debug_draw_set(true); // the overlay is the demo's default view

    // --- the camera: the FP controller over the window's event stream -----------
    var cam = camera::camera_new();
    cam.pos = SPAWN + vec3<f64> { 0.0, EYE, 0.0 };
    var st = camera::fp_new(w.handle, false);
    st.cfg.fly = false;        // gravity mode — the character walks
    st.cfg.eye_offset = EYE;   // the camera rides the feet + 1.6 m
    st.cfg.move_speed = 4.0;
    camera::fp_bind_physics(st, world, s.ch);

    // Input state (01_scene's): held keys, the cursor's last position
    // (deltas only while captured), the scripted-run interrupt flags.
    var held: bool[>..] = [];
    held.resize(KEY_MAX as i64, false);
    var inp = camera::FrameInput { .. };
    var cur_x: f64 = 0.0;
    var cur_y: f64 = 0.0;
    var cur_valid = false;
    var interrupted = false; // any movement key / click: script -> player
    var reset_flag = false;
    var dbg_flag = false;
    var prev_box = PUSH_POS;  // the push policy's delta base
    var total_dt: f64 = 0.0;
    var max_draws: i64 = 0;

    // --- render setup: the flat-color boxes + the debug overlay ------------------
    var sw: i32 = 0;
    var sh: i32 = 0;
    var rendered = false;
    var rp = render::RenderPass { handle: 0, error: [] };
    var pipe = render::Pipeline { handle: 0, uniform_size: 0, error: [] };
    var cube_mesh = default<assets::GpuMesh>();
    var rb = render::Readback { handle: 0, error: [] };
    var fbh: u64[>..] = [];
    var frame48: f32[48] = [0.0; 48];
    var tex5:  u64[>..] = [0, 0, 0, 0, 0];
    var samp5: u64[>..] = [0, 0, 0, 0, 0];
    // The zero-light block (194's invariant: output = emissive exactly
    // — the flat colors ARE the lighting). The layout rides the
    // pipeline's reflection; no light entities exist, so it is constant.
    let ident: vec4<f64>[4] = [vec4<f64> { 1.0, 0.0, 0.0, 0.0 },
                               vec4<f64> { 0.0, 1.0, 0.0, 0.0 },
                               vec4<f64> { 0.0, 0.0, 1.0, 0.0 },
                               vec4<f64> { 0.0, 0.0, 0.0, 1.0 }];
    let lights = scene::light_list_build(ident, 8);
    // The material blocks (the header's colors).
    let mat_floor = mat_color(0.35, 0.35, 0.38);
    let mat_crate = mat_color(0.78, 0.47, 0.16);
    let mat_push  = mat_color(0.22, 0.45, 0.85);
    let mat_plank = mat_color(0.30, 0.68, 0.33);
    let mat_post  = mat_color(0.62, 0.26, 0.24);
    // The overlay's material (194's: emissive 4 — clamps to white on
    // the direct-to-swapchain path; zero lights -> exact).
    var mat_dbg: f32[16] = [1.0, 1.0, 1.0, 1.0,
                            0.0, 1.0,
                            0.0, 0.0,
                            4.0, 4.0, 4.0, 0.0,
                            1.0, 1.0, 0.0, 0.0];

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

        rp = render::render_pass_create(d, info.format, 126);
        pipe = render::mesh_pipeline_lights(d, rp);
        rb = render::readback_create(d, sc, sw, sh);
        var i: i32 = 0;
        while i < info.image_count {
            var fb = render::framebuffer_create(d, rp, sc, i);
            if fb.handle != 0 { fbh.push(fb.handle); }
            i = i + 1;
        }
        rendered = cube_mesh.handle != 0 && rp.handle != 0
                && pipe.handle != 0 && rb.handle != 0
                && fbh.len == info.image_count;
        if !rendered { print("render setup failed — loop runs window-only"); }
    } else {
        print("no swapchain (no Vulkan runtime?) — window-only mode");
    }

    // Windowless runs must fail loudly (the CI gate must not pass on a
    // stale artifact); windowed runs degrade like 00/01/02/03.
    if !rendered && (engine::headless() || w.handle == 0) {
        print("FATAL: render setup failed in windowless mode");
        engine::shutdown();
        exit(1);
    }
    // The cap: headless runs (CI goldens) and degraded runs must
    // terminate; a rendered windowed run stays uncapped (the X button
    // closes it — the playground runs until the player leaves).
    var capped = engine::headless() || !rendered;

    // --- run: input -> camera -> push -> step -> sync -> hash -> draw ------------
    var f: i64 = 0;
    engine::run() { dt => {
        total_dt = total_dt + dt;
        if capped && engine::frame_count() >= FRAME_CAP {
            engine::request_close();
        }
        // The hash frame: iteration f's start holds the state after
        // exactly f steps (the previous iterations' sims) — at 600 that
        // is the gate. The golden saves one frame late (save_golden's
        // note): iteration 599's submitted frame IS the hash state.
        if f == HASH_FRAME {
            save_golden(sc, rb, "golden.ppm", f);
            let h = state_hash(world, dyn_list(s), s.ch);
            var nc = physics::contact_count(world);
            var pts: i64 = 0;
            var ci: i32 = 0;
            while ci < nc {
                var c = physics::Contact { .. };
                if physics::contact_get(world, ci, c) {
                    pts += c.num_points;
                }
                ci += 1;
            }
            print("PHYS_HASH ", hex16(h), " dyn=5 contacts=", nc,
                  " pts=", pts);
            let feet = physics::character_get_position(world, s.ch);
            print("trace: char at ", feet.x, " ", feet.y, " ", feet.z);
        }
        // Input: this frame's event snapshot (R-INP-7's one-snapshot
        // shape; the M5 action layer owns the real mapping — this is
        // the demo's direct wiring).
        inp = camera::FrameInput { .. };
        for ev in w.events {
            match ev {
                Key kk => {
                    if kk.key >= 0 && kk.key < KEY_MAX {
                        held[kk.key as i64] = kk.action != 0;
                    }
                    if kk.action == GLFW_PRESS {
                        if kk.key == KEY_R { reset_flag = true; }
                        if kk.key == KEY_F3 { dbg_flag = true; }
                        if kk.key == KEY_W || kk.key == KEY_A
                                || kk.key == KEY_S || kk.key == KEY_D
                                || kk.key == KEY_SPACE || kk.key == KEY_LSHIFT
                                || kk.key == KEY_C || kk.key == KEY_ESCAPE {
                            interrupted = true;
                        }
                        if kk.key == KEY_ESCAPE {
                            inp.capture_pressed = true;
                        }
                    }
                },
                MouseButton b => {
                    if b.action == GLFW_PRESS { interrupted = true; }
                    if b.button == MOUSE_LEFT && b.action == GLFW_PRESS
                            && !st.captured {
                        inp.capture_pressed = true;
                    }
                },
                Cursor c => {
                    if st.captured {
                        if cur_valid {
                            inp.mouse_dx = inp.mouse_dx + (c.x as f64 - cur_x);
                            inp.mouse_dy = inp.mouse_dy + (c.y as f64 - cur_y);
                        }
                        cur_x = c.x as f64;
                        cur_y = c.y as f64;
                        cur_valid = true;
                    }
                },
                _ => {}, // Closed/Resized/Char/Scroll/Unknown: not the demo's
            }
        }
        if reset_flag {
            reset_flag = false;
            // The rebuild: world_reset destroys the bodies/constraints/
            // character (the registry clears, rb.body zeroes); scene::
            // clear drops the entities; build re-poses + re-adds. The
            // camera rebinds to the new character handle.
            physics::world_reset(world);
            scene::clear();
            s = build_scene(world);
            prev_box = PUSH_POS;
            camera::fp_bind_physics(st, world, s.ch);
            print("trace: reset (frame=", f, ")");
        }
        if dbg_flag {
            dbg_flag = false;
            physics::debug_draw_set(!physics::debug_draw_enabled());
            print("trace: debug draw ",
                  if physics::debug_draw_enabled() { "on" } else { "off" },
                  " (frame=", f, ")");
        }
        // The scripted director until the player takes over (or the
        // hash frame passes); after that, the window's live input.
        var scripted = f < HASH_FRAME && !interrupted;
        if scripted {
            let so = script(f);
            cam.yaw = so.yaw;
            cam.pitch = 0.0;
            inp.forward = so.forward;
            inp.right = so.right;
            inp.jump = so.jump;
        } else if !engine::headless() {
            inp.forward = (if held[KEY_W as i64] { 1.0 } else { 0.0 })
                        - (if held[KEY_S as i64] { 1.0 } else { 0.0 });
            inp.right = (if held[KEY_D as i64] { 1.0 } else { 0.0 })
                      - (if held[KEY_A as i64] { 1.0 } else { 0.0 });
            inp.sprint = held[KEY_LSHIFT as i64];
            inp.crouch = held[KEY_C as i64];
            inp.jump = held[KEY_SPACE as i64];
        }
        // The character: camera::update's physics mode drives it (the
        // gravity/jump policy + the camera riding the feet).
        camera::update(cam, st, inp, FIXED_DT);
        // The pushable box's shove (the policy's note).
        prev_box = push_box_step(world, s.ch, s.push, s.push_h, prev_box);
        // The sim: one fixed step + the exact-pose sync (the hash's
        // source — what the draw shows is what the hash counts).
        if physics::world_step(world, FIXED_DT) != 0 {
            print("FATAL: world_step failed");
            engine::shutdown();
            exit(1);
        }
        if physics::sync(world) != 0 {
            print("FATAL: physics::sync failed");
            engine::shutdown();
            exit(1);
        }
        // The draw: the flat-color boxes + the debug overlay.
        if rendered {
            render::stats_reset();
            let idx = engine::frame_image_index();
            if idx >= 0 && idx < fbh.len {
                var fb = render::Framebuffer {
                    handle: fbh[idx as i32], error: [],
                };
                render::begin_pass(sc, rp, fb, 0, 0, sc.width as u32,
                                   sc.height as u32, 0.0, 0.0, 0.0, 1.0);
                render::pipeline_new_frame(pipe);
                // The frame block (the 48-float layout): view, proj,
                // zero lights, the camera position (the pipeline's
                // specular eye vector), no fog.
                let view = camera::view(cam);
                let proj = camera::projection(cam,
                              (sw as f64) / (sh as f64));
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
                // The solids: one scaled-cube draw per body.
                draw_body(sc, pipe, cube_mesh.handle, s.floor, FLOOR_HALF,
                          mat_floor, frame48, tex5, samp5, lights);
                draw_body(sc, pipe, cube_mesh.handle, s.crate0, CRATE_HALF,
                          mat_crate, frame48, tex5, samp5, lights);
                draw_body(sc, pipe, cube_mesh.handle, s.crate1, CRATE_HALF,
                          mat_crate, frame48, tex5, samp5, lights);
                draw_body(sc, pipe, cube_mesh.handle, s.crate2, CRATE_HALF,
                          mat_crate, frame48, tex5, samp5, lights);
                draw_body(sc, pipe, cube_mesh.handle, s.push, PUSH_HALF,
                          mat_push, frame48, tex5, samp5, lights);
                draw_body(sc, pipe, cube_mesh.handle, s.plank, PLANK_HALF,
                          mat_plank, frame48, tex5, samp5, lights);
                draw_body(sc, pipe, cube_mesh.handle, s.post, POST_HALF,
                          mat_post, frame48, tex5, samp5, lights);
                draw_body(sc, pipe, cube_mesh.handle, s.bracket, BRACKET_HALF,
                          mat_post, frame48, tex5, samp5, lights);
                // The overlay (M4-T9): wireframes + contacts + anchors.
                if physics::debug_draw(sc, pipe, d.handle, world, mat_dbg,
                                       frame48, tex5, samp5, lights) != 0 {
                    print("FATAL: debug_draw: ", render::last_error());
                    engine::shutdown();
                    exit(1);
                }
                render::end_pass(sc);
                render::readback_record(rb, sc, idx as i32);
                var stats = render::RenderStats {
                    draw_calls: 0, triangles: 0, vertices: 0 };
                render::stats_get(stats);
                if stats.draw_calls > max_draws {
                    max_draws = stats.draw_calls;
                }
            }
        }
        f += 1;
    } };
    print("frames: ", engine::frame_count(), " · sim time: ", total_dt);
    print("peak draws/frame: ", max_draws);
    if total_dt > 0.0 {
        print("avg fps: ", (engine::frame_count()) / total_dt,
              " (informational)");
    }

    // --- the validation gate (the CI validation-clean run) ------------------------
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

    // --- teardown: the world, then the render objects, then the engine -------------
    physics::world_destroy(world);
    render::readback_destroy(rb);
    var i: i64 = 0;
    while i < fbh.len {
        var fb = render::Framebuffer { handle: fbh[i], error: [] };
        render::framebuffer_destroy(fb);
        i = i + 1;
    }
    if cube_mesh.handle != 0 { assets::mesh_destroy(cube_mesh); }
    render::pipeline_destroy(pipe);
    render::render_pass_destroy(rp);
    engine::shutdown();
    print("bye");
}