// anim — skeletons & clips (from glTF), CPU pose evaluation, blending &
// crossfade, GPU skinning payload, playback, state machine, animation
// events.
// REQUIREMENTS R-ANIM-*; DESIGN.md §3/§12. Stubs at M0-T2; substance
// from M3-T1.
//
// M3-T1 (R-ANIM-1): the Skeleton/Clip types, glTF descriptor import,
// and validation — orphan joints and missing inverse bind matrices are
// clean errors, never crashes. Pure Goose (DESIGN §11): this module
// consumes the flattened glTF descriptors from assets (M1-T3) and has
// no C shim or GPU dependency of its own; playback/pose evaluation
// (M3-T3) and the skinning payload (M3-T2) build on the same data.
//
// M3-T2 (R-ANIM-2): the skinning payload — bind-pose TRS per joint
// (decomposed from the joint nodes' local transforms at load),
// pose_at (clip evaluation at a time: the core M3-T3's playback
// wraps), and skeleton_palette (hierarchy x IBM -> the 64-slot bone
// palette the pbr_skin vertex stage blends by). Still pure CPU: the
// GPU side is assets' mesh_upload_skin + render's mesh_pipeline_skin.
//
// M3-T3 (R-ANIM-3, R-ANIM-7): CUBICSPLINE evaluation in pose_at (the
// glTF Appendix C.5 hermite, tangents scaled by the key delta,
// rotations normalized), named clip markers (authored event times for
// footsteps/attacks), and the playback state machine — play/pause/stop,
// speed, loop modes (once/wrap/ping-pong), start/end range, and
// marker-crossing events queued per playback for the game to drain
// (the scene event bus that consumes them is M3-T7, DESIGN §5.3).
//
// M3-T4 (R-ANIM-4): blending — pose_mix (weighted pose composition:
// position/scale lerp, rotation slerp, bit-exact endpoints) and the
// crossfade (two clips with a time-varying weight, DESIGN §12; the
// weight ramp is what the state machine's blend transitions ride).
// Layered upper/lower body masks and additive playback (bone offsets
// on top of the skeleton) are v1.1 and deliberately stubbed out.
// R-ANIM-8 (IK) is the same boundary: bone target constraints (two-bone
// IK for feet/arms is the expected first step) would constrain the
// evaluated pose, so the extension point is the existing pose/bone API —
// pose_at's output and skeleton_palette's joint matrices, applied after
// clip evaluation and before skinning. v1 ships neither the constraint
// solver nor a dedicated API surface for it; this note + REQUIREMENTS
// §18.16 are the documented stub (M8-T5: deferred v1.1, owner engine).
//
// M3-T5 (R-ANIM-5): the animation state machine — data-driven states
// (named clip + loop + speed, each owning a playback) and ordered
// transitions (conditions on normalized speed / state timer / posted
// event ids; blend-in via an internal crossfade or immediate), the
// per-animated-entity evaluation unit (machine_update), with at most
// one transition per update (the structural cycle guard). The
// definitions are plain queryable data (the editor's list view is
// M6-T15, R-EDIT-8); marker events reach the machine's state
// playbacks (the scene bus is M3-T7).
//
// Storage follows scene.goose's arena pattern: append-only module
// arrays, 1-based handles (0 = invalid), accessors hand out owned
// copies. There is deliberately no destroy API — skeletons and clips
// are shared content (R-ANIM-6) that outlives a play cycle, and the
// arenas only grow; a failed load may leave pool space behind, which
// is harmless (the arena is the process-lifetime bump allocator).
namespace anim;

import assets;   // glTF descriptor queries (M1-T3 layer)
import vec;      // vec3 (TRS decomposition columns, compose/slerp args)
import mat;      // mul (hierarchy + palette matrix products)
import quat;     // quat_cast / slerp / compose (TRS math — ADR-01)
import math;     // sqrt (bind-column lengths)

/// Module name, for import verification and diagnostics.
/// Example:
///     let n = anim::name();   // "anim"
fn name() -> u8[:] { "anim" }

// === Data types (DESIGN §12) ==================================================

/// One skeleton: joint names, parent indices and inverse bind
/// matrices. Joints are addressed by index (the skin's joint order);
/// parents are joint indices with -1 = root (multiple roots are legal —
/// glTF rigs typically hang off a non-joint scene node). The struct
/// itself is arena-internal: offsets name runs in the flat pools below,
/// and game code reads the data through the skeleton_* accessors.
struct Skeleton {
    joint_count: i32 = 0,
    node_off:    i64 = 0,   // g_joint_nodes run start (glTF node per joint)
    parent_off:  i64 = 0,   // g_parents run start
    ibm_off:     i64 = 0,   // g_ibms run start (16 floats per joint)
    bind_off:    i64 = 0,   // g_binds run start (M3-T2: 10 TRS floats per
    // joint — the decomposed bind-pose local transform)
    name_off:  i64 = 0,     // g_names run start (NUL-terminated blob)
    sname_off: i64 = 0,     // M6-T15: g_names run start (the NUL-terminated
    // skin name skeleton_load pushes after the joint names — 0 = none)
}

/// One animation channel bound to a skeleton joint. A channel whose
/// target node is not a joint of the bound skeleton stays in the clip
/// with joint = -1 (unbound — playback skips it; animating non-joint
/// nodes is legal glTF).
struct Track {
    joint:     i32 = -1,  // skeleton joint index; -1 = unbound/invalid
    path:      i32 = 0,   // assets::PATH_TRANSLATION/ROTATION/SCALE/WEIGHTS
    interp:    i32 = 0,   // assets::INTERP_LINEAR/STEP/CUBICSPLINE
    key_count: i32 = 0,
    comp:      i32 = 0,   // floats per key (3 translation/scale, 4
    // rotation, N morph weights; CUBICSPLINE
    // triples it — in/value/out tangent triples)
    time_off:  i64 = 0,   // g_times run start (key_count floats)
    value_off: i64 = 0,   // g_values run start (key_count * comp floats)
}

/// One animation clip: its tracks plus the max key time over all of
/// them (0.0 for an empty clip). Track runs live in g_tracks; the
/// keyframe floats live in the g_times/g_values pools. Markers are
/// authored event times (M3-T3) in a private g_markers run.
struct Clip {
    track_count:  i32 = 0,
    duration:     f32 = 0.0,
    track_off:    i64 = 0,  // g_tracks run start
    marker_count: i32 = 0,  // M3-T3: named marker count
    marker_off:   i64 = 0,  // g_markers run start
    name_off:     i64 = 0,  // M6-T15: g_names run start (NUL-terminated
    // glTF anim name — clip_load fills it; 0 = no name pushed)
    skel: u32 = 0,          // M6-T15: bound skeleton handle (clip_load's
    // skel arg — the animation panel's clip filter reads it)
}

/// One named marker on a clip (M3-T3, R-ANIM-3): an authored event
/// time (a footstep, an attack) the playback fires when the playhead
/// crosses it. Names live NUL-terminated in g_marker_names.
struct Marker {
    time:     f32 = 0.0,
    name_off: i64 = 0,   // g_marker_names run start (NUL-terminated)
}

/// Playback states (playback_state / the state machine, R-ANIM-3).
const PLAYBACK_STOPPED: i32 = 0;
const PLAYBACK_PLAYING: i32 = 1;
const PLAYBACK_PAUSED:  i32 = 2;

/// Loop modes (playback_set_loop, R-ANIM-3): ONCE stops at the range
/// end; WRAP restarts at the range start; PINGPONG reflects at either
/// end (the direction flips, so the clip plays back and forth).
const LOOP_ONCE:     i32 = 0;
const LOOP_WRAP:     i32 = 1;
const LOOP_PINGPONG: i32 = 2;

/// One playback instance (M3-T3): the clip's playhead plus its state.
/// Handles are 1-based indices into g_playbacks (0 = invalid); slots
/// freed by playback_delete are reused. The pending marker events live
/// in the shared g_pb_events pool (keyed by the slot), not inline —
/// Goose forbids resizable fields in array-element structs.
struct Playback {
    skel:      u32 = 0,   // bound skeleton (0 = slot free)
    clip:      u32 = 0,   // bound clip
    time:      f32 = 0.0, // playhead, within [start, end]
    state:     i32 = 0,   // PLAYBACK_STOPPED/PLAYING/PAUSED
    speed:     f32 = 1.0, // time multiplier (negative = reverse)
    loop_mode: i32 = 0,   // LOOP_ONCE/LOOP_WRAP/LOOP_PINGPONG
    start:     f32 = 0.0, // playback range (clamped to [0, duration])
    end:       f32 = 0.0,
    dir:       f32 = 1.0, // +1/-1: ping-pong's current heading
}

/// One fired marker event, drained by playback_drain_events (M3-T3):
/// the clip-space marker index (resolve the name with
/// clip_marker_name) and the marker's authored time. DESIGN §5.3's
/// flat-struct event shape; the scene event bus that consumes these
/// is M3-T7.
struct PlaybackEvent {
    marker: i32 = 0,
    time:   f32 = 0.0,
}

/// One crossfade (M3-T4, R-ANIM-4): two clips on one skeleton with a
/// weight ramping 0 (fully clip A) -> 1 (fully clip B) over `duration`
/// seconds; crossfade_pose mixes the two evaluated poses at the current
/// weight. Handles are 1-based indices into g_crossfades (0 = invalid);
/// freed slots are reused. Both playheads keep advancing past the end
/// of the fade (clamped at each clip's duration). Crossfades do NOT
/// fire markers — playbacks own that (M3-T3). Additive playback and
/// layered body masks are v1.1 (R-ANIM-4).
struct Crossfade {
    skel:     u32 = 0,   // bound skeleton (0 = slot free)
    clip_a:   u32 = 0,   // the outgoing clip
    clip_b:   u32 = 0,   // the incoming clip
    time_a:   f32 = 0.0, // playhead A (clamped to [0, duration of A])
    time_b:   f32 = 0.0, // playhead B (clamped to [0, duration of B])
    weight:   f32 = 0.0, // blend weight toward B, clamped to [0, 1]
    duration: f32 = 0.0, // ramp time (0 = the first update jumps to 1)
}

/// Transition conditions (machine_update evaluates them in the
/// transition's insertion order — insertion order IS the priority).
/// COND_ANY always fires; COND_TIMER fires once the state has been
/// current for >= threshold seconds; COND_SPEED fires when the
/// normalized speed input is >= threshold; COND_SLOW fires when it is
/// < threshold (the pair gives hysteresis); COND_EVENT fires when a
/// pending posted event (machine_post_event) carries the transition's
/// event id.
const COND_ANY:   i32 = 0;
const COND_TIMER: i32 = 1;
const COND_SPEED: i32 = 2;
const COND_SLOW:  i32 = 3;
const COND_EVENT: i32 = 4;

/// One state of an animation state machine (M3-T5, R-ANIM-5): a named
/// clip with its loop mode and playback speed. The state owns an
/// internal playback (the handle); entering a state restarts its
/// playback from the top.
struct AnimState {
    name_off:  i64 = 0,   // g_anim_names run start (NUL-terminated)
    clip:      u32 = 0,   // the clip the state plays
    loop_mode: i32 = 0,   // LOOP_ONCE/LOOP_WRAP/LOOP_PINGPONG
    speed:     f32 = 1.0, // the playback's speed multiplier
    playback:  u32 = 0,   // the state's internal playback handle
}

/// One transition: from state `from` (or -1 = ANY state) to state `to`
/// when `cond` holds, blending over `blend` seconds (0 = immediate).
/// `threshold` is the TIMER/SPEED/COND_SLOW parameter; `event` is the
/// COND_EVENT id. Plain data — the editor reads definitions back
/// through the machine_transition accessor (R-EDIT-8's list view is
/// M6-T15; the graph editor is v1.1).
struct AnimTransition {
    from:      i32 = -1,  // source state (-1 = any state)
    to:        i32 = 0,   // target state
    cond:      i32 = 0,   // COND_*
    threshold: f32 = 0.0, // TIMER seconds / SPEED threshold
    event:     i32 = 0,   // COND_EVENT id
    blend:     f32 = 0.0, // blend-in seconds (0 = immediate)
}

/// One animation state machine (M3-T5): the per-animated-entity
/// evaluation unit — a game entity owns one machine handle and calls
/// machine_update once per frame. States/transitions live in the
/// g_anim_states/g_anim_trans runs named by the offsets; `current` is
/// the live state (-1 = not started); an active blend rides an
/// internal crossfade handle (0 = none).
struct AnimMachine {
    skel:        u32 = 0,   // bound skeleton (0 = slot free)
    entry:       i32 = -1,  // entry state (-1 = unset)
    current:     i32 = -1,  // current state (-1 = not started)
    state_off:   i64 = 0,   // g_anim_states run start
    state_count: i32 = 0,
    trans_off:   i64 = 0,   // g_anim_transitions run start
    trans_count: i32 = 0,
    state_time:  f32 = 0.0, // seconds the current state has been current
    xfade:       u32 = 0,   // active crossfade (0 = none)
}

/// A posted event id awaiting the machine's next update (the pool is
/// keyed by machine slot; events live only until that update, fired
/// or not).
struct MEvent {
    machine: i32 = 0,
    id:      i32 = 0,
}

// === Arenas (append-only; scene.goose pattern) =================================

// M3-T3: pending marker events, keyed by playback slot (the pool is
// append/fire-ordered; drain copies one playback's events out and
// compacts the rest — FIFO per playback, DESIGN §5.3).
struct PBEvent {
    pb:     i32 = 0,     // playback slot index (handle - 1)
    marker: i32 = 0,     // marker index within the clip
    time:   f32 = 0.0,   // the marker's authored time
}

var g_skeletons:   Skeleton[>..] = [];
var g_joint_nodes: i32[>..]      = []; // glTF node index per joint (-1 = none)
var g_parents:     i32[>..]      = []; // parent joint index per joint (-1 = root)
var g_ibms:        f32[>..]      = []; // inverse bind matrices, 16 floats each
var g_binds:       f32[>..]      = []; // M3-T2: bind-pose TRS per joint
// (10 floats: t3 q4 s3 — the decomposed joint-node local transform)
var g_names:          u8[>..]             = []; // NUL-terminated joint names, concatenated
var g_clips:          Clip[>..]           = [];
var g_tracks:         Track[>..]          = [];
var g_times:          f32[>..]            = []; // keyframe times, per-track runs
var g_values:         f32[>..]            = []; // keyframe values, per-track runs
var g_markers:        Marker[>..]         = []; // M3-T3: per-clip marker runs
var g_marker_names:   u8[>..]             = []; // M3-T3: NUL-terminated marker names
var g_playbacks:      Playback[>..]       = []; // M3-T3: playback instances
var g_pb_events:      PBEvent[>..]        = [];
var g_crossfades:     Crossfade[>..]      = []; // M3-T4: crossfade instances
var g_anim_states:    AnimState[>..]      = []; // M3-T5: per-machine state runs
var g_anim_trans:     AnimTransition[>..] = []; // M3-T5: per-machine transition runs
var g_anim_names:     u8[>..]             = []; // M3-T5: NUL-terminated state names
var g_machines:       AnimMachine[>..]    = []; // M3-T5: state machine instances
var g_machine_events: MEvent[>..]         = []; // M3-T5: pending posted event ids
var g_last_error:     u8[>..]             = [];

/// The last failure reason (empty when the last call succeeded).
/// Example:
///     let e = anim::last_error();
fn last_error() -> u8[>..] {
    var out: u8[>..] = [];
    for i in 0..g_last_error.len { out.push(g_last_error[i]); }
    return out;
}

// private: the module's error-message setter — every
// private: refusal path records through it (last_error reads it back).
fn set_error(msg: const u8[:]) {
    g_last_error.resize(0, 0);
    for i in 0..msg.len { g_last_error.push(msg[i]); }
}

// === Validation (M3-T1: orphan joints, missing IBMs -> error) ==================

// private: skeleton_new's parts validation.
/// Structural validation shared by skeleton_build and skeleton_load.
/// Returns false + sets last_error on the first problem found:
///   - joint_count <= 0, or a parts array whose length disagrees
///   - missing inverse bind matrix (ibms must hold exactly 16 floats
///     per joint; a short pool means joints lack their bind matrix)
///   - name blob without joint_count NUL-terminated names
///   - orphan joint: a parent index outside [-1, joint_count-1], or a
///     parent cycle (a joint whose chain never reaches a root)
fn skel_validate(joint_count: i32, parents: i32[:], ibms: f32[:],
                 names: const u8[:]) -> bool {
    let n = joint_count as i64;
    if joint_count <= 0 {
        set_error(str("skeleton has no joints"));
        return false;
    }
    if parents.len != n {
        set_error(str("parents length ", parents.len, " != joint count ", n));
        return false;
    }
    if ibms.len != n * 16 {
        set_error(str("missing inverse bind matrix for joint ", ibms.len / 16));
        return false;
    }
    // Names: exactly joint_count NUL-terminated strings back to back.
    var at: i64 = 0;
    for j in 0..n {
        var saw_nul = false;
        while at < names.len {
            let b = names[at];
            at += 1;
            if b == 0 { saw_nul = true; break; }
        }
        if !saw_nul {
            set_error(str("name blob truncated at joint ", j));
            return false;
        }
    }
    // Parent range: -1 (root) or another joint.
    for j in 0..n {
        let p = parents[j];
        if p < -1 || p >= joint_count {
            set_error(str("orphan joint ", j, ": parent ", p, " out of range"));
            return false;
        }
    }
    // Parent cycles — iterative walk with an explicit chain (DESIGN
    // §11: no recursion over structures whose depth we don't control).
    // state: 0 unvisited, 1 on the current walk, 2 verified acyclic.
    var state: i32[>..] = [];
    for i in 0..n { state.push(0); }
    for j in 0..n {
        if state[j] == 2 { continue; }
        var chain: i64[>..] = [];
        var cur = j;
        var cyclic = false;
        while cur >= 0 {
            if state[cur] == 1 { cyclic = true; break; }
            if state[cur] == 2 { break; }
            state[cur] = 1;
            chain.push(cur);
            cur = parents[cur];
        }
        if cyclic {
            set_error(str("orphan joint ", j, ": parent cycle"));
            return false;
        }
        for c in 0..chain.len { state[chain[c]] = 2; }
    }
    return true;
}

// === Skeleton construction ======================================================

// private: skeleton_bind_trs's matrix->TRS helper.
/// Decompose one column-major 16-float matrix into TRS: 10 floats
/// {t:3, q:4 (x,y,z,w), s:3}. Scale = the basis columns' lengths,
/// rotation = quat_cast of the normalized columns, translation =
/// elements 12..14 (M3-T2's bind storage: pose evaluation and the
/// palette rebuild from TRS, so the bind pose stores as TRS too).
/// A zero-length column (degenerate scale) keeps the identity rotation
/// and that column's zero scale; a MIRRORED matrix (negative
/// determinant) decomposes to the nearest proper rotation — the same
/// limitation normalToWorld has (mesh_pbr.slang). Short input: the
/// identity TRS.
fn mat_trs_decompose(m: f32[:]) -> f32[10] {
    // Identity: t (0,0,0), q (0,0,0,1), s (1,1,1).
    var out: f32[10] = [0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0, 1.0, 1.0, 1.0];
    if m.len < 16 { return out; }
    out[0] = m[12];
    out[1] = m[13];
    out[2] = m[14];
    let sx = sqrt(m[0] * m[0] + m[1] * m[1] + m[2] * m[2]);
    let sy = sqrt(m[4] * m[4] + m[5] * m[5] + m[6] * m[6]);
    let sz = sqrt(m[8] * m[8] + m[9] * m[9] + m[10] * m[10]);
    out[7] = sx;
    out[8] = sy;
    out[9] = sz;
    if sx <= 0.0 || sy <= 0.0 || sz <= 0.0 {
        return out; // degenerate: identity rotation + the zero scales
    }
    let q = quat_cast([vec3<f32> { m[0] / sx, m[1] / sx, m[2] / sx },
                       vec3<f32> { m[4] / sy, m[5] / sy, m[6] / sy },
                       vec3<f32> { m[8] / sz, m[9] / sz, m[10] / sz }]);
    out[3] = q.x;
    out[4] = q.y;
    out[5] = q.z;
    out[6] = q.w;
    return out;
}

/// Build a skeleton from parts (copied into the arena). The canonical
/// constructor + validator — see skel_validate for the rules. `names`
/// is joint_count NUL-terminated names concatenated ("Hip\0Spine\0");
/// `nodes` carries the source glTF node index per joint (-1 = none:
/// procedural rigs have no node provenance; skinning binds by joint
/// index either way, M3-T2). `binds` is the bind pose: 16 column-major
/// floats per joint (the joint nodes' local transforms — what
/// skeleton_load reads from the glTF file) or EMPTY for an
/// all-identity bind (procedural rigs and the test fixtures). Each
/// matrix is decomposed to TRS (mat_trs_decompose) for storage.
/// Returns the skeleton handle (0 = failure; last_error() has the
/// reason).
/// Example:
///     var ibms: f32[>..] = []; ibms.resize(32, 0.0);  // 2 joints x 16
///     var nodes: i32[>..] = []; nodes.push(10); nodes.push(11);
///     var binds: f32[>..] = [];
///     var parents: i32[>..] = []; parents.push(-1); parents.push(0);
///     var h = anim::skeleton_build(2, parents, ibms, "Hip\0Spine\0",
///                                  nodes, binds);
fn skeleton_build(joint_count: i32, parents: i32[:], ibms: f32[:],
                  names: const u8[:], nodes: i32[:], binds: f32[:]) -> u32 {
    if !skel_validate(joint_count, parents, ibms, names) { return 0; }
    if nodes.len != joint_count {
        set_error(str("nodes length ", nodes.len, " != joint count ", joint_count));
        return 0;
    }
    let nb = joint_count as i64;
    if binds.len != 0 && binds.len != nb * 16 {
        set_error(str("binds length ", binds.len, " != joint count ", nb, " x 16"));
        return 0;
    }
    var skel = Skeleton {
        joint_count: joint_count,
        node_off:    g_joint_nodes.len,
        parent_off:  g_parents.len,
        ibm_off:     g_ibms.len,
        bind_off:    g_binds.len,
        name_off:    g_names.len,
    };
    for i in 0..nodes.len { g_joint_nodes.push(nodes[i]); }
    for i in 0..parents.len { g_parents.push(parents[i]); }
    for i in 0..ibms.len { g_ibms.push(ibms[i]); }
    for i in 0..names.len { g_names.push(names[i]); }
    for j in 0..nb {
        if binds.len == 0 {
            // All-identity bind: push the identity TRS (t0 q0001 s111).
            for i in 0..10 { g_binds.push(0.0); }
            let b = skel.bind_off + j * 10;
            g_binds[b + 6] = 1.0; // q.w
            g_binds[b + 7] = 1.0; // s.x
            g_binds[b + 8] = 1.0; // s.y
            g_binds[b + 9] = 1.0; // s.z
        } else {
            let trs = mat_trs_decompose(binds[j * 16..(j + 1) * 16]);
            for i in 0..10 { g_binds.push(trs[i]); }
        }
    }
    g_skeletons.push(skel);
    return g_skeletons.len as u32;
}

/// Load a skeleton from a glTF document's skin descriptor (R-ANIM-1):
/// joint names from the node names, parent indices mapped through the
/// node hierarchy (a joint whose node parent is not itself a joint is
/// a root), inverse bind matrices from the skin. On top of
/// skeleton_build's structural rules: the skin must exist with >= 1
/// joint, every joint node must resolve, and every joint node must be
/// reachable from some scene root — an unreachable joint is an orphan
/// (its world transform can never be computed). Returns the skeleton
/// handle (0 = failure; last_error() has the reason). The skeleton
/// carries the skin's glTF name (M6-T15: skeleton_name reads it —
/// pushed after the joint-name run, so joint names are undisturbed).
/// Example:
///     var path = "rig.gltf";
///     var doc = assets::gltf_load(path);
///     var skel = anim::skeleton_load(doc, 0);   // skin 0
///     if skel == 0 { print("rig failed: ", anim::last_error()); }
fn skeleton_load(doc: assets::GltfDoc, skin: i32) -> u32 {
    if doc.handle == 0 {
        set_error(str("null glTF document"));
        return 0;
    }
    // The shim reports joint_count 0 (not -1) for an out-of-range
    // skin, so bound-check the index against the skin count first.
    let skin_count = assets::gltf_skin_count(doc);
    if skin < 0 || skin >= skin_count {
        set_error(str("skin index out of range"));
        return 0;
    }
    let joint_count = assets::gltf_skin_joint_count(doc, skin);
    if joint_count == 0 {
        set_error(str("skin has no joints"));
        return 0;
    }
    // Scene reachability: iterative walk from every scene root (DESIGN
    // §11: explicit stack, no recursion). A document with no scenes
    // skips the check — there is nothing to be orphaned from.
    let node_count = assets::gltf_node_count(doc);
    var seen: bool[>..] = [];
    for i in 0..node_count { seen.push(false); }
    var stack: i32[>..] = [];
    let scenes = assets::gltf_scene_count(doc);
    for s in 0..scenes {
        let roots = assets::gltf_scene_root_count(doc, s);
        for r in 0..roots {
            let root = assets::gltf_scene_root(doc, s, r);
            if root >= 0 { stack.push(root); }
        }
    }
    while stack.len > 0 {
        let node = stack.pop();
        if node < 0 || node >= node_count || seen[node] { continue; }
        seen[node] = true;
        let kids = assets::gltf_node_child_count(doc, node);
        for c in 0..kids {
            let kid = assets::gltf_node_child(doc, node, c);
            if kid >= 0 { stack.push(kid); }
        }
    }
    // Gather per-joint data. node_of maps glTF node -> joint index so
    // the parent pass below can resolve hierarchies in O(1) whatever
    // order skin.joints lists them in.
    var node_of: i32[>..] = [];
    for i in 0..node_count { node_of.push(-1); }
    var parents: i32[>..] = [];
    var ibms:    f32[>..] = [];
    var binds:   f32[>..] = [];
    var nodes:   i32[>..] = [];
    var names:   u8[>..]  = [];
    for j in 0..joint_count {
        let node = assets::gltf_skin_joint(doc, skin, j);
        if node < 0 || node >= node_count {
            set_error(str("orphan joint ", j, ": skin references no valid node"));
            return 0;
        }
        if !seen[node] {
            set_error(str("orphan joint ", j, ": node ", node,
                          " not reachable from any scene root"));
            return 0;
        }
        node_of[node] = j;
        nodes.push(node);
        let ibm = assets::gltf_skin_ibm(doc, skin, j);
        if ibm.len != 16 {
            set_error(str("missing inverse bind matrix for joint ", j));
            return 0;
        }
        for i in 0..ibm.len { ibms.push(ibm[i]); }
        // Bind pose (M3-T2): the joint node's local transform — the
        // identity for a node without a TRS (gltf_node_transform's
        // contract), which is what makes a consistent rig's bind palette
        // the identity.
        let bt = assets::gltf_node_transform(doc, node);
        for i in 0..bt.len { binds.push(bt[i]); }
        let nm = assets::gltf_node_name(doc, node);
        for i in 0..nm.len { names.push(nm[i]); }
        names.push(0);
    }
    // Parent indices: the node's parent when it is also a joint, else
    // a root (-1). Runs after the map is fully populated.
    for j in 0..joint_count {
        let p = assets::gltf_node_parent(doc, nodes[j]);
        if p >= 0 && p < node_count && node_of[p] >= 0 {
            parents.push(node_of[p]);
        } else {
            parents.push(-1);
        }
    }
    let s = skeleton_build(joint_count, parents, ibms, names, nodes, binds);
    if s == 0 { return 0; }
    // M6-T15: the skeleton-level name — the skin's glTF name, pushed
    // AFTER the joint-name run (name_off still points at the joints,
    // so skeleton_joint_name is undisturbed). skeleton_build alone
    // leaves sname_off at 0 (no name); skeleton_name reads this.
    let snm = assets::gltf_skin_name(doc, skin);
    let soff = g_names.len;
    for i in 0..snm.len { g_names.push(snm[i]); }
    g_names.push(0);
    g_skeletons[(s - 1) as i64].sname_off = soff;
    return s;
}

// === Skeleton accessors =========================================================

/// True when `s` names a live skeleton (handle = arena slot + 1).
/// Example:
///     var s: u32 = 0;   // a skeleton handle
///     let ok = anim::skeleton_valid(s);
fn skeleton_valid(s: u32) -> bool {
    return s >= 1 && (s - 1) < g_skeletons.len;
}

/// Live skeletons in the arena (diagnostic, the mesh/texture/image
/// live-count pattern in assets). Skeletons are CPU-only resources —
/// no GPU buffers ever exist for them (the per-entity palette rides
/// each draw's binding-14 payload) — so this counts RESOURCE
/// allocations: N animated entities sharing one skeleton (R-ANIM-6)
/// show one entry. The arena is append-only (no skeleton_delete in
/// v1; resources live for the process), so the count only grows.
/// Example:
///     var doc = assets::gltf_load("rig.gltf");
///     let before = anim::skeleton_live_count();
///     let skel = anim::skeleton_load(doc, 0);
///     assert(anim::skeleton_live_count() == before + 1);
fn skeleton_live_count() -> i32 { return g_skeletons.len as i32; }

/// Joint count (-1 for an invalid handle).
/// Example:
///     var s: u32 = 0;   // a skeleton handle
///     let n = anim::skeleton_joint_count(s);
fn skeleton_joint_count(s: u32) -> i32 {
    if !skeleton_valid(s) { return -1; }
    return g_skeletons[(s - 1) as i64].joint_count;
}

/// The glTF node index a joint came from (-1 invalid/out of range or a
/// procedural rig; provenance for bind-pose work, M3-T2).
/// Example:
///     var s: u32 = 0;   // a skeleton handle
///     var j: i32 = 0;
///     let node = anim::skeleton_joint_node(s, j);
fn skeleton_joint_node(s: u32, j: i32) -> i32 {
    if !skeleton_valid(s) || j < 0 { return -1; }
    let skel = g_skeletons[(s - 1) as i64];
    if j >= skel.joint_count { return -1; }
    return g_joint_nodes[skel.node_off + j];
}

/// Parent joint index (-1 = root, or an invalid handle/index — check
/// skeleton_valid + skeleton_joint_count first to tell them apart).
/// Example:
///     var s: u32 = 0;   // a skeleton handle
///     var j: i32 = 0;
///     let p = anim::skeleton_parent(s, j);
fn skeleton_parent(s: u32, j: i32) -> i32 {
    if !skeleton_valid(s) || j < 0 { return -1; }
    let skel = g_skeletons[(s - 1) as i64];
    if j >= skel.joint_count { return -1; }
    return g_parents[skel.parent_off + j];
}

/// Joint name (empty for an invalid handle/index).
/// Example:
///     var s: u32 = 0;   // a skeleton handle
///     var j: i32 = 0;
///     let n = anim::skeleton_joint_name(s, j);
fn skeleton_joint_name(s: u32, j: i32) -> u8[>..] {
    var out: u8[>..] = [];
    if !skeleton_valid(s) || j < 0 { return out; }
    let skel = g_skeletons[(s - 1) as i64];
    if j >= skel.joint_count { return out; }
    var at = skel.name_off;
    for k in 0..j {
        while at < g_names.len && g_names[at] != 0 { at += 1; }
        at += 1; // skip the NUL
    }
    while at < g_names.len && g_names[at] != 0 {
        out.push(g_names[at]);
        at += 1;
    }
    return out;
}

/// The skeleton's name — the glTF skin name skeleton_load stored
/// (M6-T15: the animation panel's skeleton combo reads it). Empty for
/// an invalid handle, an unnamed skin, or a skeleton built directly
/// with skeleton_build (sname_off stays 0 — only skeleton_load fills
/// it).
/// Example:
///     var skel: u32 = 0;   // a skeleton handle
///     var nm = anim::skeleton_name(skel);  // "Rig" for the fixtures
fn skeleton_name(s: u32) -> u8[>..] {
    var out: u8[>..] = [];
    if !skeleton_valid(s) { return out; }
    let skel = g_skeletons[(s - 1) as i64];
    if skel.sname_off == 0 { return out; }
    var at = skel.sname_off;
    while at < g_names.len && g_names[at] != 0 {
        out.push(g_names[at]);
        at += 1;
    }
    return out;
}

/// Inverse bind matrix, 16 floats column-major (empty for an invalid
/// handle/index).
/// Example:
///     var s: u32 = 0;   // a skeleton handle
///     var j: i32 = 0;
///     let m = anim::skeleton_ibm(s, j);
fn skeleton_ibm(s: u32, j: i32) -> f32[>..] {
    var out: f32[>..] = [];
    if !skeleton_valid(s) || j < 0 { return out; }
    let skel = g_skeletons[(s - 1) as i64];
    if j >= skel.joint_count { return out; }
    out.resize(16, 0.0);
    for i in 0..16 { out[i] = g_ibms[skel.ibm_off + j * 16 + i]; }
    return out;
}

/// Bind-pose TRS, 10 floats {t:3, q:4 (x,y,z,w), s:3} (empty for an
/// invalid handle/index) — the decomposed joint-node local transform
/// (M3-T2). pose_at starts from it; the all-identity bind is
/// t(0,0,0) q(0,0,0,1) s(1,1,1).
/// Example:
///     var s: u32 = 0;   // a skeleton handle
///     var j: i32 = 0;
///     let t = anim::skeleton_bind_trs(s, j);
fn skeleton_bind_trs(s: u32, j: i32) -> f32[>..] {
    var out: f32[>..] = [];
    if !skeleton_valid(s) || j < 0 { return out; }
    let skel = g_skeletons[(s - 1) as i64];
    if j >= skel.joint_count { return out; }
    out.resize(10, 0.0);
    for i in 0..10 { out[i] = g_binds[skel.bind_off + j * 10 + i]; }
    return out;
}

// === Clip loading ===============================================================

/// Load an animation clip from a glTF document, binding its channels to
/// `skel`'s joints by node (R-ANIM-1): each channel becomes a track
/// (joint, path, interpolation, keyframe times + values); a channel
/// targeting a node that is not a joint of `skel` stays in the clip
/// unbound (joint = -1 — playback skips it). duration is the max key
/// time over all tracks. Returns the clip handle (0 = failure;
/// last_error() has the reason).
/// Example:
///     var doc = assets::gltf_load("rig.gltf");
///     var skel: u32 = 0;   // a skeleton handle
///     var clip = anim::clip_load(doc, 0, skel);
///     print("tracks ", anim::clip_track_count(clip),
///           " in ", anim::clip_duration(clip), "s");
fn clip_load(doc: assets::GltfDoc, anim: i32, skel: u32) -> u32 {
    if doc.handle == 0 {
        set_error(str("null glTF document"));
        return 0;
    }
    if !skeleton_valid(skel) {
        set_error(str("invalid skeleton handle ", skel));
        return 0;
    }
    if anim < 0 || anim >= assets::gltf_anim_count(doc) {
        set_error(str("animation index out of range"));
        return 0;
    }
    // Build locally; commit to the arenas only once every channel
    // checked out, so a failure leaves no half-track behind.
    var tracks:      Track[>..] = [];
    var times_pool:  f32[>..]   = [];
    var values_pool: f32[>..]   = [];
    var duration:    f32        = 0.0;
    let chan_count = assets::gltf_anim_chan_count(doc, anim);
    for c in 0..chan_count {
        let node = assets::gltf_anim_chan_node(doc, anim, c);
        let keys = assets::gltf_anim_keys(doc, anim, c);
        let times = assets::gltf_anim_times(doc, anim, c);
        let values = assets::gltf_anim_values(doc, anim, c);
        if keys <= 0 || times.len != keys {
            set_error(str("channel ", c, ": keyframe data unreadable"));
            return 0;
        }
        if values.len % keys != 0 {
            set_error(str("channel ", c, ": value count not a multiple of key count"));
            return 0;
        }
        // Bind the channel's node to a joint of this skeleton, if any.
        var joint: i32 = -1;
        let jc = skeleton_joint_count(skel);
        for j in 0..jc {
            if skeleton_joint_node(skel, j) == node { joint = j; break; }
        }
        let time_off = times_pool.len;
        for i in 0..times.len { times_pool.push(times[i]); }
        let value_off = values_pool.len;
        for i in 0..values.len { values_pool.push(values[i]); }
        for i in 0..times.len {
            if times[i] > duration { duration = times[i]; }
        }
        tracks.push(Track {
            joint:     joint,
            path:      assets::gltf_anim_chan_path(doc, anim, c),
            interp:    assets::gltf_anim_chan_interp(doc, anim, c),
            key_count: keys as i32,
            comp:      (values.len / keys) as i32,
            time_off:  time_off,
            value_off: value_off,
        });
    }
    // The channel loop recorded the tracks' offsets against the
    // clip-LOCAL pools; the pools commit to the global g_times/
    // g_values below, so the offsets need the global bases — without
    // this, the second clip loaded in a process would read the first
    // clip's keyframes (latent since M3-T1: every test loaded one
    // clip per process until M3-T3's playback suite).
    let times_base = g_times.len;
    let values_base = g_values.len;
    for i in 0..tracks.len {
        tracks[i].time_off += times_base;
        tracks[i].value_off += values_base;
    }
    for i in 0..tracks.len { g_tracks.push(tracks[i]); }
    for i in 0..times_pool.len { g_times.push(times_pool[i]); }
    for i in 0..values_pool.len { g_values.push(values_pool[i]); }
    // M6-T15: the clip's name — the glTF anim's name (empty when the
    // fixture leaves it unnamed), NUL-terminated in g_names. Pushed
    // before the Clip commit so name_off is the run's start; the
    // animation panel's clip combo reads it via clip_name.
    let aname = assets::gltf_anim_name(doc, anim);
    let name_off = g_names.len;
    for i in 0..aname.len { g_names.push(aname[i]); }
    g_names.push(0);
    var clip = Clip {
        track_count: chan_count,
        duration:    duration,
        track_off:   g_tracks.len - tracks.len,
        name_off:    name_off,
        skel:        skel,
    };
    g_clips.push(clip);
    return g_clips.len as u32;
}

// === Clip accessors =============================================================

/// True when `c` names a live clip (handle = arena slot + 1).
/// Example:
///     var c: u32 = 0;   // a clip handle
///     let ok = anim::clip_valid(c);
fn clip_valid(c: u32) -> bool {
    return c >= 1 && (c - 1) < g_clips.len;
}

/// Track count (-1 for an invalid handle).
/// Example:
///     var c: u32 = 0;   // a clip handle
///     let n = anim::clip_track_count(c);
fn clip_track_count(c: u32) -> i32 {
    if !clip_valid(c) { return -1; }
    return g_clips[(c - 1) as i64].track_count;
}

/// Clip duration in seconds: the max key time over all tracks (0.0 for
/// an invalid handle or an empty clip).
/// Example:
///     var c: u32 = 0;   // a clip handle
///     let d = anim::clip_duration(c);
fn clip_duration(c: u32) -> f32 {
    if !clip_valid(c) { return 0.0; }
    return g_clips[(c - 1) as i64].duration;
}

/// The live clip count (M6-T15: the animation panel enumerates clips
/// with this + clip_name/clip_skeleton — handles are 1-based).
/// Example:
///     var i: i64 = 1;
///     while i <= anim::clip_count() { let c = i as u32; i += 1; }
fn clip_count() -> i32 { return g_clips.len as i32; }

/// The clip's name — the glTF anim name clip_load stored (empty for
/// an invalid handle or an unnamed anim).
/// Example:
///     var walk: u32 = 0;   // a clip handle
///     var nm = anim::clip_name(walk);  // "Walk" for the fixtures
fn clip_name(c: u32) -> u8[>..] {
    var out: u8[>..] = [];
    if !clip_valid(c) { return out; }
    let clip = g_clips[(c - 1) as i64];
    if clip.name_off == 0 { return out; }
    var at = clip.name_off;
    while at < g_names.len && g_names[at] != 0 {
        out.push(g_names[at]);
        at += 1;
    }
    return out;
}

/// The skeleton handle the clip is bound to (clip_load binds every
/// clip to exactly one skeleton; 0 for an invalid handle). The
/// animation panel filters its clip list through this.
/// Example:
///     var c: u32 = 0;   // a clip handle
///     var skel: u32 = 0;   // a skeleton handle
///     if anim::clip_skeleton(c) == skel { }
fn clip_skeleton(c: u32) -> u32 {
    if !clip_valid(c) { return 0; }
    return g_clips[(c - 1) as i64].skel;
}

/// Track metadata (an invalid handle/index yields the default Track —
/// joint = -1; check clip_track_count first).
/// Example:
///     var c: u32 = 0;   // a clip handle
///     let t = anim::clip_track(c, 0);
fn clip_track(c: u32, t: i32) -> Track {
    if !clip_valid(c) || t < 0 { return Track { .. }; }
    let clip = g_clips[(c - 1) as i64];
    if t >= clip.track_count { return Track { .. }; }
    return g_tracks[clip.track_off + t];
}

/// Keyframe times of one track, key_count floats (empty for an invalid
/// handle/index).
/// Example:
///     var c: u32 = 0;   // a clip handle
///     let times = anim::clip_track_times(c, 0);
fn clip_track_times(c: u32, t: i32) -> f32[>..] {
    var out: f32[>..] = [];
    if !clip_valid(c) || t < 0 { return out; }
    let clip = g_clips[(c - 1) as i64];
    if t >= clip.track_count { return out; }
    let trk = g_tracks[clip.track_off + t];
    out.resize(trk.key_count, 0.0);
    for i in 0..trk.key_count { out[i] = g_times[trk.time_off + i]; }
    return out;
}

/// Keyframe values of one track, key_count * comp floats (empty for an
/// invalid handle/index).
/// Example:
///     var c: u32 = 0;   // a clip handle
///     let vals = anim::clip_track_values(c, 0);
fn clip_track_values(c: u32, t: i32) -> f32[>..] {
    var out: f32[>..] = [];
    if !clip_valid(c) || t < 0 { return out; }
    let clip = g_clips[(c - 1) as i64];
    if t >= clip.track_count { return out; }
    let trk = g_tracks[clip.track_off + t];
    out.resize(trk.key_count * trk.comp, 0.0);
    for i in 0..trk.key_count * trk.comp { out[i] = g_values[trk.value_off + i]; }
    return out;
}

// === Clip markers (M3-T3, R-ANIM-3) =============================================

/// Attach a named marker at `time` on clip `c` — an authored event
/// time (a footstep, an attack) that playback fires when the playhead
/// crosses it (R-ANIM-3's "named markers"; glTF has no marker concept,
/// so markers are engine-side, attached by game/editor code). Markers
/// keep insertion order; clip_marker_* reads them back in that order.
/// False + last_error() on an invalid handle, an empty name, or a
/// NaN/negative time. Storage note: the clip's marker run is copied to
/// the arena tail on every add (the pool is append-only and Goose
/// forbids resizable fields in array-element structs; adds are
/// author-time, so the copy is negligible — the abandoned run's space
/// is harmless in a bump arena).
/// Example:
///     var clip: u32 = 0;   // a clip handle
///     anim::clip_add_marker(clip, "step_l", 0.25);
fn clip_add_marker(c: u32, name: const u8[:], time: f32) -> bool {
    if !clip_valid(c) {
        set_error(str("invalid clip handle ", c));
        return false;
    }
    if name.len == 0 {
        set_error(str("marker name is empty"));
        return false;
    }
    if is_nan(time) || time < 0.0 {
        set_error(str("marker time must be a non-negative number"));
        return false;
    }
    let clip = g_clips[(c - 1) as i64];
    // The name into the blob, NUL-terminated (skeleton name pattern).
    let name_off = g_marker_names.len;
    for i in 0..name.len { g_marker_names.push(name[i]); }
    g_marker_names.push(0);
    // Copy the clip's run to the tail, then append (see doc comment).
    let base = g_markers.len;
    for i in 0..clip.marker_count {
        let m = g_markers[clip.marker_off + i];
        g_markers.push(m);
    }
    g_markers.push(Marker { time: time, name_off: name_off });
    g_clips[(c - 1) as i64].marker_off = base;
    g_clips[(c - 1) as i64].marker_count = clip.marker_count + 1;
    return true;
}

/// Marker count (-1 for an invalid handle).
/// Example:
///     var c: u32 = 0;   // a clip handle
///     let n = anim::clip_marker_count(c);
fn clip_marker_count(c: u32) -> i32 {
    if !clip_valid(c) { return -1; }
    return g_clips[(c - 1) as i64].marker_count;
}

/// Authored time of marker `i` (-1.0 for an invalid handle/index).
/// Example:
///     var c: u32 = 0;   // a clip handle
///     let t = anim::clip_marker_time(c, 0);
fn clip_marker_time(c: u32, i: i32) -> f32 {
    if !clip_valid(c) || i < 0 { return -1.0; }
    let clip = g_clips[(c - 1) as i64];
    if i >= clip.marker_count { return -1.0; }
    return g_markers[clip.marker_off + i].time;
}

/// Name of marker `i` (empty for an invalid handle/index).
/// Example:
///     var c: u32 = 0;   // a clip handle
///     let n = anim::clip_marker_name(c, 0);
fn clip_marker_name(c: u32, i: i32) -> u8[>..] {
    var out: u8[>..] = [];
    if !clip_valid(c) || i < 0 { return out; }
    let clip = g_clips[(c - 1) as i64];
    if i >= clip.marker_count { return out; }
    let m = g_markers[clip.marker_off + i];
    var at = m.name_off;
    while at < g_marker_names.len && g_marker_names[at] != 0 {
        out.push(g_marker_names[at]);
        at += 1;
    }
    return out;
}

// === Pose evaluation (M3-T2 — the core M3-T3's playback wraps) ==================

// private: the track sampler's key-segment search — the
// private: interpolation paths share it.
/// The keyframe segment around time `tt` in a track's times run (the
/// pool + the run's start/count): the pair of key indices to blend
/// plus the blend factor u. Before the first key: (0, 0, 0); at/after
/// the last: (k-1, k-1, 0); between: the binary-searched bracket with
/// u = (tt - t0) / (t1 - t0), 0 when the two times coincide. STEP
/// tracks use the segment's lower index alone (the value HOLDS until
/// the next key — glTF's STEP semantics); u == 0 likewise takes the
/// lower key's value verbatim, which keeps t == 0 bit-exact on the
/// bind pose (no interpolate-then-round-trip through slerp's normalize).
fn key_seg(times: f32[:], off: i64, k: i64, tt: f32) -> i64, i64, f32 {
    if k <= 1 || tt <= times[off] { return 0, 0, 0.0; }
    if tt >= times[off + k - 1] { return k - 1, k - 1, 0.0; }
    // Largest i in [0, k-2] with times[off + i] <= tt.
    var lo: i64 = 0;
    var hi: i64 = k - 1;
    while lo + 1 < hi {
        let mid = (lo + hi) / 2;
        if times[off + mid] <= tt {
            lo = mid;
        } else {
            hi = mid;
        }
    }
    let t0 = times[off + lo];
    let d = times[off + lo + 1] - t0;
    var u: f32 = 0.0;
    if d > 0.0 { u = (tt - t0) / d; }
    return lo, lo + 1, u;
}

/// Evaluate clip `c` on skeleton `s` at time `t` into the caller's
/// `out` buffer: the pose as joint_count * 10 TRS floats
/// {t:3, q:4 (x,y,z,w), s:3} per joint. The allocation-free twin of
/// pose_at (M7-T2, R-NF-2): `out` must already hold exactly
/// skeleton_joint_count(s) * 10 floats (a reused buffer costs nothing
/// after the first sample — a per-frame crowd of skinned entities
/// would otherwise churn one allocation per entity per frame). Starts
/// from the bind pose and applies every bound track: LINEAR lerps
/// translations/scales and slerps rotations, STEP holds the previous
/// key's value, CUBICSPLINE hermites per component (glTF Appendix C.5,
/// tangents scaled by the key delta; interpolated rotations are
/// normalized); t clamps to [0, clip duration]. Later tracks win on a
/// duplicate joint+path (glTF channels may overlap). Unbound tracks
/// (joint = -1: the channel targets a non-joint node) and PATH_WEIGHTS
/// (morph targets — no morph API yet) are skipped. Sampling at a
/// keyframe time is bit-exact (the hold path takes the key's value
/// verbatim — no interpolate-then-round-trip). Returns false on a bad
/// handle, a wrong-sized `out` or a malformed track (last_error() has
/// the reason; `out` is unspecified then — pose_at's empty-array
/// failure shape, buffered).
/// Example:
///     var skel: u32 = 0;   // a skeleton handle
///     var clip: u32 = 0;   // a clip handle
///     var pose: f32[>..] = [];
///     pose.resize((anim::skeleton_joint_count(skel) as i64) * 10, 0.0);
///     if anim::pose_at_into(skel, clip, 0.5, pose) {
///         var pal: f32[>..] = []; pal.resize(1024, 0.0);
///         anim::skeleton_palette(skel, pose, pal);
///     }
fn pose_at_into(s: u32, c: u32, t: f32, out: f32[:]) -> bool {
    if !skeleton_valid(s) {
        set_error(str("invalid skeleton handle ", s));
        return false;
    }
    if !clip_valid(c) {
        set_error(str("invalid clip handle ", c));
        return false;
    }
    let skel = g_skeletons[(s - 1) as i64];
    let clip = g_clips[(c - 1) as i64];
    let n = skel.joint_count as i64;
    // The caller's buffer must hold exactly the pose (the strict
    // skeleton_palette contract — no silent resize: a reused buffer
    // that drifts from the rig is a bug worth failing on).
    if out.len != n * 10 {
        set_error(str("pose buffer must hold ", n * 10,
                      " floats, got ", out.len));
        return false;
    }
    // Start from the bind pose.
    for i in 0..n * 10 { out[i] = g_binds[skel.bind_off + i]; }
    var tt = t;
    if tt < 0.0 { tt = 0.0; }
    if tt > clip.duration { tt = clip.duration; }
    for k in 0..clip.track_count {
        let trk = g_tracks[clip.track_off + k];
        if trk.joint < 0 { continue; } // unbound: non-joint node
        if trk.path == assets::PATH_WEIGHTS { continue; } // morph: M3-T3+
        let vc = trk.comp as i64;
        // CUBICSPLINE carries in/value/out tangent triples: comp is
        // 3x the base (9 translation/scale, 12 rotation).
        let cub = trk.interp == assets::INTERP_CUBICSPLINE;
        let mult: i64 = if cub { 3 } else { 1 };
        if (trk.path == assets::PATH_TRANSLATION
            || trk.path == assets::PATH_SCALE) && vc != 3 * mult {
            set_error(str("track ", k, ": translation/scale needs ", 3 * mult,
                          " components, got ", trk.comp));
            return false;
        }
        if trk.path == assets::PATH_ROTATION && vc != 4 * mult {
            set_error(str("track ", k, ": rotation needs ", 4 * mult,
                          " components, got ", trk.comp));
            return false;
        }
        let i0, i1, u = key_seg(g_times, trk.time_off,
                                trk.key_count, tt);
        let b = trk.joint as i64 * 10;
        let v0 = trk.value_off + i0 * vc;
        let v1 = trk.value_off + i1 * vc;
        let hold = trk.interp == assets::INTERP_STEP || u == 0.0;
        // CUBICSPLINE: the key's value slot starts after the in-tangent
        // (glTF stores in/value/out per key); LINEAR/STEP read the
        // value in place.
        let vd: i64 = if cub { vc / 3 } else { 0 };
        // Hermite coefficients (glTF Appendix C.5), tangents scaled by
        // the key delta t_d; only a CUBICSPLINE track reads them.
        let t2 = u * u;
        let t3 = t2 * u;
        let td = g_times[trk.time_off + i1] - g_times[trk.time_off + i0];
        let h00 = 2.0 * t3 - 3.0 * t2 + 1.0;
        let h10 = td * (t3 - 2.0 * t2 + u);
        let h01 = -2.0 * t3 + 3.0 * t2;
        let h11 = td * (t3 - t2);
        if trk.path == assets::PATH_ROTATION {
            let q0 = quat<f32> { g_values[v0 + vd], g_values[v0 + vd + 1],
                                 g_values[v0 + vd + 2], g_values[v0 + vd + 3] };
            if hold {
                out[b + 3] = q0.x;
                out[b + 4] = q0.y;
                out[b + 5] = q0.z;
                out[b + 6] = q0.w;
            } else if cub {
                // Per-component hermite, then normalize (the spec's
                // quaternion rule); a degenerate all-zero blend falls
                // back to the lower key's value instead of dividing by
                // a zero length.
                for ci in 0..4 {
                    out[b + 3 + ci] = h00 * g_values[v0 + vd + ci]
                        + h10 * g_values[v0 + 2 * vd + ci]
                        + h01 * g_values[v1 + vd + ci]
                        + h11 * g_values[v1 + ci];
                }
                let nrm = sqrt(out[b + 3] * out[b + 3]
                             + out[b + 4] * out[b + 4]
                             + out[b + 5] * out[b + 5]
                             + out[b + 6] * out[b + 6]);
                if nrm > 0.0 {
                    for ci in 0..4 {
                        out[b + 3 + ci] = out[b + 3 + ci] / nrm;
                    }
                } else {
                    out[b + 3] = q0.x;
                    out[b + 4] = q0.y;
                    out[b + 5] = q0.z;
                    out[b + 6] = q0.w;
                }
            } else {
                let q1 = quat<f32> { g_values[v1], g_values[v1 + 1],
                                     g_values[v1 + 2], g_values[v1 + 3] };
                let q = slerp(q0, q1, u);
                out[b + 3] = q.x;
                out[b + 4] = q.y;
                out[b + 5] = q.z;
                out[b + 6] = q.w;
            }
        } else {
            // Translation / scale: per-component lerp (STEP/hold takes
            // the lower key's value verbatim; CUBICSPLINE hermites the
            // same slots). Scale lands in the TRS scale slot (7..9),
            // translation in the position slot (0..2).
            let sb = if trk.path == assets::PATH_SCALE { b + 7 } else { b };
            for ci in 0..3 {
                let a = g_values[v0 + vd + ci];
                if hold {
                    out[sb + ci] = a;
                } else if cub {
                    out[sb + ci] = h00 * g_values[v0 + vd + ci]
                        + h10 * g_values[v0 + 2 * vd + ci]
                        + h01 * g_values[v1 + vd + ci]
                        + h11 * g_values[v1 + ci];
                } else {
                    out[sb + ci] = a + (g_values[v1 + vd + ci] - a) * u;
                }
            }
        }
    }
    return true;
}

/// Evaluate clip `c` on skeleton `s` at time `t`: the pose as
/// joint_count * 10 TRS floats {t:3, q:4 (x,y,z,w), s:3} per joint
/// (owned copy; empty = failure, last_error() has the reason). The
/// allocating convenience twin of pose_at_into (M7-T2) — per-frame
/// crowds should reuse one buffer through pose_at_into instead (R-NF-2
/// churn). Bit-exact with pose_at_into by construction: the same walk
/// over the same tracks, into a fresh array.
/// Example:
///     var skel: u32 = 0;   // a skeleton handle
///     var clip: u32 = 0;   // a clip handle
///     var pose = anim::pose_at(skel, clip, 0.5);
///     var pal: f32[>..] = []; pal.resize(1024, 0.0);
///     anim::skeleton_palette(skel, pose, pal);
fn pose_at(s: u32, c: u32, t: f32) -> f32[>..] {
    var out: f32[>..] = [];
    if !skeleton_valid(s) {
        set_error(str("invalid skeleton handle ", s));
        return out;
    }
    if !clip_valid(c) {
        set_error(str("invalid clip handle ", c));
        return out;
    }
    out.resize((skeleton_joint_count(s) as i64) * 10, 0.0);
    if !pose_at_into(s, c, t, out) {
        var empty: f32[>..] = [];
        return empty;
    }
    return out;
}

// === Bone palette (M3-T2, R-ANIM-2) =============================================

/// The bone palette's budget — SKIN_BONE_COUNT in mesh_pbr.slang. The
/// reflected palette block is PALETTE_BONES * 64 bytes; render.goose
/// binds it and the C draw path validates the payload against the
/// reflection, so all three agree on this number.
const PALETTE_BONES: i64 = 64;

/// Compose the bone palette for `s` at `pose` (pose_at's joint_count *
/// 10 TRS floats) into `out` — exactly PALETTE_BONES * 16 floats,
/// column-major, palette[k] = global[k] x inverse_bind[k] (the glTF
/// convention: the palette carries WORLD-space joint transforms, so
/// the pbr_skin variant draws with an identity world push). Slots past
/// joint_count are identity. The hierarchy walk is iterative (DESIGN
/// §11): a joint's global is built from its parent's, parents before
/// children whatever order the joint list is in. A skeleton wider than
/// the palette budget, a short pose, or a short `out` is a clean error
/// (false + last_error()).
///
/// The skeleton's own hierarchy IS the transform root: a joint whose
/// node parent is not a joint becomes a root here, so transforms on
/// NON-joint ancestors (e.g. an animated Armature node) are not part
/// of the palette — scene integration (M3-T8) draws skinned meshes
/// under the rig root and the palette carries the rest.
///
/// Instancing (R-ANIM-6, M3-T6): N entities sharing one skeleton +
/// mesh draw the SAME mesh handle with per-entity palettes — and the
/// entity's PLACEMENT rides the palette too (skinned draws ignore the
/// world push): bake an instance transform T into the palette by
/// multiplying it into every slot (for a translation, that is adding
/// its x/y/z to each 16-float slot's floats 12/13/14 — exact for an
/// affine P). test/unit/170_instancing pins the pattern.
/// Example:
///     var skel: u32 = 0;   // a skeleton handle
///     var clip: u32 = 0;   // a clip handle
///     var t: f32 = 0.5;
///     var pose = anim::pose_at(skel, clip, t);
///     var pal: f32[>..] = []; pal.resize(1024, 0.0);
///     if anim::skeleton_palette(skel, pose, pal) { /* draw */ }
fn skeleton_palette(s: u32, pose: f32[:], out: f32[:]) -> bool {
    if !skeleton_valid(s) {
        set_error(str("invalid skeleton handle ", s));
        return false;
    }
    if out.len != PALETTE_BONES * 16 {
        set_error(str("palette buffer must hold ", PALETTE_BONES * 16,
                      " floats, got ", out.len));
        return false;
    }
    let skel = g_skeletons[(s - 1) as i64];
    let n = skel.joint_count as i64;
    if n > PALETTE_BONES {
        set_error(str("skeleton has ", n, " joints — the bone palette holds ",
                      PALETTE_BONES));
        return false;
    }
    if pose.len != n * 10 {
        set_error(str("pose must hold ", n * 10, " TRS floats, got ", pose.len));
        return false;
    }
    // Hierarchy walk: global[k] = parent_global x local[k] (roots:
    // global = local). Iterative with an explicit chain — skel_validate
    // already ruled out cycles, so the walk terminates; the length
    // guard below is belt-and-braces.
    var globals: f32[>..] = [];
    globals.resize(n * 16, 0.0);
    var done: bool[>..] = [];
    for i in 0..n { done.push(false); }
    for j in 0..n {
        if done[j] { continue; }
        var chain: i64[>..] = [];
        var cur = j;
        // Walk up to the root (parent -1) or an already-done ancestor.
        while cur >= 0 && !done[cur] {
            chain.push(cur);
            cur = g_parents[skel.parent_off + cur];
        }
        if chain.len > n {
            set_error(str("parent cycle at joint ", j));
            return false;
        }
        var ci = chain.len;
        while ci > 0 {
            ci -= 1; // parents first: the chain ends at a root
            let jj = chain[ci];
            let b = jj * 10;
            let local = compose(
                vec3<f32> { pose[b], pose[b + 1], pose[b + 2] },
                quat<f32> { pose[b + 3], pose[b + 4], pose[b + 5], pose[b + 6] },
                vec3<f32> { pose[b + 7], pose[b + 8], pose[b + 9] });
            let p = g_parents[skel.parent_off + jj];
            var gw = local;
            if p >= 0 {
                gw = mul(assets::mat4_of(globals[p * 16..(p + 1) * 16]), local);
            }
            let gf = assets::mat4_flat(gw);
            for i in 0..16 { globals[jj * 16 + i] = gf[i]; }
            done[jj] = true;
        }
    }
    // palette[k] = global[k] x ibm[k]; identity padding past the joints.
    for k in 0..n {
        let g = assets::mat4_of(globals[k * 16..(k + 1) * 16]);
        let ibm = assets::mat4_of(g_ibms[skel.ibm_off + k * 16..]);
        let pf = assets::mat4_flat(mul(g, ibm));
        for i in 0..16 { out[k * 16 + i] = pf[i]; }
    }
    for k in n..PALETTE_BONES {
        let o = k * 16;
        for i in 0..16 { out[o + i] = 0.0; }
        out[o] = 1.0;
        out[o + 5] = 1.0;
        out[o + 10] = 1.0;
        out[o + 15] = 1.0;
    }
    return true;
}

// === Playback (M3-T3, R-ANIM-3) ==================================================

/// True when `pb` names a live playback slot (handle = arena slot +
/// 1). Slots freed by playback_delete are reused, so a stale handle
/// may name a NEW instance — delete playbacks you're done with.
/// Example:
///     var pb: u32 = 0;   // a playback handle
///     let ok = anim::playback_valid(pb);
fn playback_valid(pb: u32) -> bool {
    if pb < 1 || pb > g_playbacks.len { return false; }
    let p = g_playbacks[(pb - 1) as i64];
    return p.skel != 0 && p.clip != 0;
}

/// Create a playback of clip `c` on skeleton `s`: stopped, playhead at
/// the range start (0), speed 1, LOOP_ONCE. 0 + last_error() on an
/// invalid handle. Freed slots are reused.
/// Example:
///     var skel: u32 = 0;   // a skeleton handle
///     var clip: u32 = 0;   // a clip handle
///     var pb = anim::playback_new(skel, clip);
///     anim::playback_play(pb);
fn playback_new(s: u32, c: u32) -> u32 {
    if !skeleton_valid(s) {
        set_error(str("invalid skeleton handle ", s));
        return 0;
    }
    if !clip_valid(c) {
        set_error(str("invalid clip handle ", c));
        return 0;
    }
    let clip = g_clips[(c - 1) as i64];
    var p = Playback {
        skel:  s, clip: c, time: 0.0, state: PLAYBACK_STOPPED,
        speed: 1.0, loop_mode: LOOP_ONCE, start: 0.0,
        end:   clip.duration, dir: 1.0,
    };
    var slot: i64 = -1;
    for i in 0..g_playbacks.len {
        if g_playbacks[i].skel == 0 { slot = i; break; }
    }
    if slot >= 0 {
        g_playbacks[slot] = p;
    } else {
        g_playbacks.push(p);
        slot = g_playbacks.len - 1;
    }
    return (slot + 1) as u32;
}

// private: the playback event pool's compaction —
// private: drain and delete share it.
/// Copy slot `idx`'s pending events out (fire order) and compact them
/// from the pool. Shared by drain and delete.
fn pb_events_take(idx: i32, out: PlaybackEvent[>..]&) {
    var kept: PBEvent[>..] = [];
    for i in 0..g_pb_events.len {
        let e = g_pb_events[i];
        if e.pb != idx {
            kept.push(e);
        } else {
            out.push(PlaybackEvent { marker: e.marker, time: e.time });
        }
    }
    g_pb_events = copy(kept);
}

// private: the playback update's marker-firing path.
/// Fire the clip markers a traversal crossed into the pending pool.
/// Forward segments own (a, b] — b inclusive, the playhead reaches it;
/// backward segments own [b, a). Events go out in marker-time order
/// (selection sort — markers are few). Returns the event count.
fn pb_fire(clip: Clip, idx: i32, a: f32, b: f32, forward: bool) -> i32 {
    var hits: i64[>..] = [];
    for m in 0..clip.marker_count {
        let mk = g_markers[clip.marker_off + m];
        let in_seg = if forward {
            mk.time > a && mk.time <= b
        } else {
            mk.time >= b && mk.time < a
        };
        if in_seg { hits.push(m); }
    }
    // Selection sort by marker time (strict < keeps the earliest of
    // equal times first).
    let n = hits.len;
    for s_ in 0..n {
        var best = s_;
        for k in s_ + 1..n {
            if g_markers[clip.marker_off + hits[k]].time
                < g_markers[clip.marker_off + hits[best]].time {
                best = k;
            }
        }
        let tmp = hits[s_]; hits[s_] = hits[best]; hits[best] = tmp;
    }
    for i in 0..hits.len {
        let m = hits[i];
        g_pb_events.push(PBEvent {
            pb:     idx,
            marker: m as i32,
            time:   g_markers[clip.marker_off + m].time,
        });
    }
    return hits.len as i32;
}

/// Free a playback slot (its pending events go with it). False +
/// last_error() on an invalid handle; the slot is reusable.
/// Example:
///     var pb: u32 = 0;   // a playback handle
///     anim::playback_delete(pb);
fn playback_delete(pb: u32) -> bool {
    if !playback_valid(pb) {
        set_error(str("invalid playback handle ", pb));
        return false;
    }
    let slot = (pb - 1) as i64;
    var drop: PlaybackEvent[>..] = [];
    pb_events_take((pb - 1) as i32, drop);
    g_playbacks[slot].skel = 0;
    g_playbacks[slot].clip = 0;
    return true;
}

/// Playback state: PLAYBACK_STOPPED/PLAYING/PAUSED (-1 invalid).
/// Example:
///     var pb: u32 = 0;   // a playback handle
///     let st = anim::playback_state(pb);
fn playback_state(pb: u32) -> i32 {
    if !playback_valid(pb) { return -1; }
    return g_playbacks[(pb - 1) as i64].state;
}

/// Playhead time within the range (0.0 for an invalid handle).
/// Example:
///     var pb: u32 = 0;   // a playback handle
///     let t = anim::playback_time(pb);
fn playback_time(pb: u32) -> f32 {
    if !playback_valid(pb) { return 0.0; }
    return g_playbacks[(pb - 1) as i64].time;
}

/// Ping-pong's current heading: +1 forward, -1 backward (1.0 for an
/// invalid handle).
/// Example:
///     var pb: u32 = 0;   // a playback handle
///     let d = anim::playback_direction(pb);
fn playback_direction(pb: u32) -> f32 {
    if !playback_valid(pb) { return 1.0; }
    return g_playbacks[(pb - 1) as i64].dir;
}

/// The speed multiplier (0.0 for an invalid handle; negative plays
/// backward). M6-T15: the animation panel's speed slider reads it.
/// Example:
///     var pb: u32 = 0;   // a playback handle
///     var sp = anim::playback_speed(pb);
fn playback_speed(pb: u32) -> f32 {
    if !playback_valid(pb) { return 0.0; }
    return g_playbacks[(pb - 1) as i64].speed;
}

/// The loop mode: LOOP_ONCE/LOOP_WRAP/LOOP_PINGPONG (LOOP_ONCE —
/// playback_new's default — for an invalid handle).
/// Example:
///     var pb: u32 = 0;   // a playback handle
///     if anim::playback_loop(pb) == anim::LOOP_WRAP { }
fn playback_loop(pb: u32) -> i32 {
    if !playback_valid(pb) { return LOOP_ONCE; }
    return g_playbacks[(pb - 1) as i64].loop_mode;
}

/// The bound clip handle (0 for an invalid handle).
/// Example:
///     var pb: u32 = 0;   // a playback handle
///     let c = anim::playback_clip(pb);
fn playback_clip(pb: u32) -> u32 {
    if !playback_valid(pb) { return 0; }
    return g_playbacks[(pb - 1) as i64].clip;
}

/// The bound skeleton handle (0 for an invalid handle).
/// Example:
///     var pb: u32 = 0;   // a playback handle
///     let s = anim::playback_skeleton(pb);
fn playback_skeleton(pb: u32) -> u32 {
    if !playback_valid(pb) { return 0; }
    return g_playbacks[(pb - 1) as i64].skel;
}

/// Start the playback. From a stop at/past the range end this
/// restarts from the range start; from a pause (or a stop after a
/// seek) it resumes where the playhead is. False + last_error() on an
/// invalid handle.
/// Example:
///     var pb: u32 = 0;   // a playback handle
///     anim::playback_play(pb);
fn playback_play(pb: u32) -> bool {
    if !playback_valid(pb) {
        set_error(str("invalid playback handle ", pb));
        return false;
    }
    let slot = (pb - 1) as i64;
    var p = g_playbacks[slot];
    if p.state == PLAYBACK_STOPPED && p.time >= p.end {
        p.time = p.start;
    }
    p.state = PLAYBACK_PLAYING;
    g_playbacks[slot] = p;
    return true;
}

/// Pause: the playhead holds (advance becomes a no-op). False +
/// last_error() on an invalid handle; pausing a non-playing playback
/// is a no-op success.
/// Example:
///     var pb: u32 = 0;   // a playback handle
///     anim::playback_pause(pb);
fn playback_pause(pb: u32) -> bool {
    if !playback_valid(pb) {
        set_error(str("invalid playback handle ", pb));
        return false;
    }
    let slot = (pb - 1) as i64;
    var p = g_playbacks[slot];
    if p.state == PLAYBACK_PLAYING { p.state = PLAYBACK_PAUSED; }
    g_playbacks[slot] = p;
    return true;
}

/// Stop: paused, playhead back at the range start, heading reset.
/// Pending events stay queued — drain them first if you need them.
/// False + last_error() on an invalid handle.
/// Example:
///     var pb: u32 = 0;   // a playback handle
///     anim::playback_stop(pb);
fn playback_stop(pb: u32) -> bool {
    if !playback_valid(pb) {
        set_error(str("invalid playback handle ", pb));
        return false;
    }
    let slot = (pb - 1) as i64;
    var p = g_playbacks[slot];
    p.state = PLAYBACK_STOPPED;
    p.time = p.start;
    p.dir = 1.0;
    g_playbacks[slot] = p;
    return true;
}

/// Set the speed multiplier (finite required; negative plays
/// backward). False + last_error() on an invalid handle / NaN.
/// Example:
///     var pb: u32 = 0;   // a playback handle
///     anim::playback_set_speed(pb, 1.0);
fn playback_set_speed(pb: u32, s: f32) -> bool {
    if !playback_valid(pb) {
        set_error(str("invalid playback handle ", pb));
        return false;
    }
    if is_nan(s) {
        set_error(str("speed is not a number"));
        return false;
    }
    g_playbacks[(pb - 1) as i64].speed = s;
    return true;
}

/// Set the loop mode: LOOP_ONCE (stop at the range end), LOOP_WRAP
/// (restart at the range start), LOOP_PINGPONG (reflect at either
/// end). False + last_error() on an invalid handle / unknown mode.
/// Example:
///     var pb: u32 = 0;   // a playback handle
///     anim::playback_set_loop(pb, 1);
fn playback_set_loop(pb: u32, mode: i32) -> bool {
    if !playback_valid(pb) {
        set_error(str("invalid playback handle ", pb));
        return false;
    }
    if mode != LOOP_ONCE && mode != LOOP_WRAP && mode != LOOP_PINGPONG {
        set_error(str("unknown loop mode ", mode));
        return false;
    }
    g_playbacks[(pb - 1) as i64].loop_mode = mode;
    return true;
}

/// Set the playback range, clamped to [0, clip duration] (start <= end
/// required after clamping); the playhead clamps into the new range.
/// False + last_error() on an invalid handle / NaN / inverted range.
/// Example:
///     var pb: u32 = 0;   // a playback handle
///     anim::playback_set_range(pb, 0.0, 2.0);
fn playback_set_range(pb: u32, start: f32, end: f32) -> bool {
    if !playback_valid(pb) {
        set_error(str("invalid playback handle ", pb));
        return false;
    }
    if is_nan(start) || is_nan(end) {
        set_error(str("range bounds must be numbers"));
        return false;
    }
    let dur = g_clips[(g_playbacks[(pb - 1) as i64].clip - 1) as i64].duration;
    var s = start;
    if s < 0.0 { s = 0.0; }
    if s > dur { s = dur; }
    var e = end;
    if e < 0.0 { e = 0.0; }
    if e > dur { e = dur; }
    if s > e {
        set_error(str("range start ", s, " after end ", e));
        return false;
    }
    let slot = (pb - 1) as i64;
    var p = g_playbacks[slot];
    p.start = s;
    p.end = e;
    if p.time < s { p.time = s; }
    if p.time > e { p.time = e; }
    g_playbacks[slot] = p;
    return true;
}

/// Seek: move the playhead to `t`, clamped into the range. Fires no
/// markers (seeking is not a traversal) and leaves the state alone.
/// False + last_error() on an invalid handle / NaN.
/// Example:
///     var pb: u32 = 0;   // a playback handle
///     anim::playback_seek(pb, 1.0);
fn playback_seek(pb: u32, t: f32) -> bool {
    if !playback_valid(pb) {
        set_error(str("invalid playback handle ", pb));
        return false;
    }
    if is_nan(t) {
        set_error(str("seek time is not a number"));
        return false;
    }
    let slot = (pb - 1) as i64;
    var p = g_playbacks[slot];
    var tt = t;
    if tt < p.start { tt = p.start; }
    if tt > p.end { tt = p.end; }
    p.time = tt;
    g_playbacks[slot] = p;
    return true;
}

/// Advance the playhead by `dt` seconds (scaled by speed) and fire the
/// markers it crosses; returns the event count, or -1 + last_error()
/// on an invalid handle / non-finite dt. Stopped/paused playbacks
/// don't move (0). Loop handling per playback_set_loop: ONCE stops at
/// the range end (going backward it clamps at the start and keeps
/// playing); WRAP restarts at the other end; PINGPONG reflects and
/// flips the heading. Marker convention: a segment owns (a, b] going
/// forward / [b, a) backward, so a marker fires once per crossing and
/// never at a segment's starting point — a marker at the range start
/// therefore never fires forward (place markers strictly inside the
/// range). An absurd dt (more than 4096 range lengths in one advance)
/// clamps into range instead of wrapping forever.
/// Example:
///     var pb: u32 = 0;   // a playback handle
///     anim::playback_advance(pb, 1.0 / 60.0);
fn playback_advance(pb: u32, dt: f32) -> i32 {
    if !playback_valid(pb) {
        set_error(str("invalid playback handle ", pb));
        return -1;
    }
    if !is_finite(dt) {
        set_error(str("dt is not a finite number"));
        return -1;
    }
    let slot = (pb - 1) as i64;
    var p = g_playbacks[slot];
    if p.state != PLAYBACK_PLAYING { return 0; }
    // dir carries ping-pong's heading; speed carries reverse (a
    // negative speed flips both the sign and — via dir — the ping-pong
    // reflections keep working).
    let delta = dt * p.speed * p.dir;
    if delta == 0.0 { return 0; }
    let clip = g_clips[(p.clip - 1) as i64];
    let span = p.end - p.start;
    if span <= 0.0 { return 0; }
    var t = p.time;
    var rem = delta;
    var fired: i32 = 0;
    var steps: i32 = 0;
    while rem != 0.0 {
        steps += 1;
        if steps > 4096 {
            // Absurd dt: clamp into range (one frame should never get
            // here — wrapping thousands of times would).
            if t < p.start { t = p.start; }
            if t > p.end { t = p.end; }
            rem = 0.0;
            break;
        }
        var bound = if rem > 0.0 { p.end } else { p.start };
        var dist = bound - t;
        if (rem > 0.0 && dist > rem) || (rem < 0.0 && dist < rem) {
            // The boundary isn't reached: traverse the whole remainder.
            fired += pb_fire(clip, (pb - 1) as i32, t, t + rem, rem > 0.0);
            t = t + rem;
            rem = 0.0;
            break;
        }
        if rem > 0.0 {
            fired += pb_fire(clip, (pb - 1) as i32, t, p.end, true);
            rem = rem - (p.end - t);
            t = p.end;
            if p.loop_mode == LOOP_ONCE {
                p.state = PLAYBACK_STOPPED;
                rem = 0.0;
                break;
            }
            if p.loop_mode == LOOP_WRAP {
                t = p.start;
                continue;
            }
            p.dir = -1.0; // PINGPONG: reflect at the end
            rem = -rem;
        } else {
            fired += pb_fire(clip, (pb - 1) as i32, p.start, t, false);
            rem = rem + (t - p.start);
            t = p.start;
            if p.loop_mode == LOOP_ONCE {
                rem = 0.0; // clamp at the start; keep playing
                break;
            }
            if p.loop_mode == LOOP_WRAP {
                t = p.end;
                continue;
            }
            p.dir = 1.0; // PINGPONG: reflect at the start
            rem = -rem;
        }
    }
    p.time = t;
    g_playbacks[slot] = p;
    return fired;
}

/// Drain this playback's pending marker events (fire order) and clear
/// them — the per-frame poll DESIGN §5.3 describes; M3-T7 routes them
/// into the scene event bus. Empty on an invalid handle.
/// Example:
///     var pb: u32 = 0;   // a playback handle
///     var clip: u32 = 0;   // a clip handle
///     for ev in anim::playback_drain_events(pb) {
///         print("marker ", anim::clip_marker_name(clip, ev.marker));
///     }
fn playback_drain_events(pb: u32) -> PlaybackEvent[>..] {
    var out: PlaybackEvent[>..] = [];
    if !playback_valid(pb) {
        set_error(str("invalid playback handle ", pb));
        return out;
    }
    pb_events_take((pb - 1) as i32, out);
    return out;
}

/// Evaluate the pose at the current playhead (pose_at at time());
/// empty on failure (pose_at's errors).
/// Example:
///     var pb: u32 = 0;   // a playback handle
///     var skel: u32 = 0;   // a skeleton handle
///     var pal: f32[>..] = [];
///     var pose = anim::playback_pose(pb);
///     anim::skeleton_palette(skel, pose, pal);
fn playback_pose(pb: u32) -> f32[>..] {
    var empty: f32[>..] = [];
    if !playback_valid(pb) {
        set_error(str("invalid playback handle ", pb));
        return empty;
    }
    let p = g_playbacks[(pb - 1) as i64];
    return pose_at(p.skel, p.clip, p.time);
}

// === Blending (M3-T4, R-ANIM-4) ==================================================

/// Mix two poses (each joint_count * 10 TRS floats, the pose_at layout)
/// at weight `w`: position and scale lerp per component, rotation
/// slerps (shortest path; near-parallel pairs nlerp — the stdlib's
/// slerp). `w` clamps to [0, 1]; the endpoints return the input pose
/// BIT-EXACTLY (w <= 0 copies a, w >= 1 copies b — no interpolate-
/// then-round-trip). Empty + last_error() on mismatched lengths, a
/// length that is not a multiple of 10, or a non-finite weight.
/// Example:
///     var pose_a: f32[>..] = [];
///     var pose_b: f32[>..] = [];
///     var pose = anim::pose_mix(pose_a, pose_b, 0.5);
fn pose_mix(a: f32[:], b: f32[:], w: f32) -> f32[>..] {
    if a.len != b.len {
        set_error(str("pose lengths differ: ", a.len, " vs ", b.len));
        return [];
    }
    if a.len % 10 != 0 {
        set_error(str("pose length ", a.len, " is not a multiple of 10"));
        return [];
    }
    if is_nan(w) || is_inf(w) {
        set_error(str("mix weight is not a finite number"));
        return [];
    }
    var out: f32[>..] = [];
    out.resize(a.len, 0.0);
    var t = w;
    if t < 0.0 { t = 0.0; }
    if t > 1.0 { t = 1.0; }
    if t == 0.0 {
        for i in 0..a.len { out[i] = a[i]; }
        return out;
    }
    if t == 1.0 {
        for i in 0..a.len { out[i] = b[i]; }
        return out;
    }
    for j in 0..a.len / 10 {
        let o = j * 10;
        // Position + scale: per-component lerp.
        for i in 0..3 { out[o + i] = a[o + i] + (b[o + i] - a[o + i]) * t; }
        for i in 0..3 {
            out[o + 7 + i] = a[o + 7 + i] + (b[o + 7 + i] - a[o + 7 + i]) * t;
        }
        // Rotation: slerp (sign-corrected, nlerp fallback near-parallel).
        let q0 = quat<f32> { a[o + 3], a[o + 4], a[o + 5], a[o + 6] };
        let q1 = quat<f32> { b[o + 3], b[o + 4], b[o + 5], b[o + 6] };
        let q = slerp(q0, q1, t);
        out[o + 3] = q.x;
        out[o + 4] = q.y;
        out[o + 5] = q.z;
        out[o + 6] = q.w;
    }
    return out;
}

/// True when `xf` names a live crossfade slot (handle = slot + 1).
/// Slots freed by crossfade_delete are reused, so a stale handle may
/// name a NEW instance — delete crossfades you're done with.
/// Example:
///     var xf: u32 = 0;   // a crossfade handle
///     let ok = anim::crossfade_valid(xf);
fn crossfade_valid(xf: u32) -> bool {
    if xf < 1 || xf > g_crossfades.len { return false; }
    let x = g_crossfades[(xf - 1) as i64];
    return x.skel != 0 && x.clip_a != 0 && x.clip_b != 0;
}

/// Start a crossfade from clip `ca` to clip `cb` on skeleton `s`: both
/// playheads at 0, weight 0 (fully A), ramping to 1 (fully B) over
/// `duration` seconds of crossfade_update time (0 = the first update
/// with dt >= 0 jumps straight to B). The crossfade does not start
/// playing anything by itself — drive it with crossfade_update each
/// frame. 0 + last_error() on invalid handles or a negative/NaN
/// duration. Freed slots are reused.
/// Example:
///     var skel: u32 = 0;   // a skeleton handle
///     var idle: u32 = 0;   // clip handles
///     var walk: u32 = 0;
///     var dt: f32 = 0.016;
///     var xf = anim::crossfade_new(skel, idle, walk, 0.25);
///     // per frame:
///     anim::crossfade_update(xf, dt);
///     var pose = anim::crossfade_pose(xf);
fn crossfade_new(s: u32, ca: u32, cb: u32, duration: f32) -> u32 {
    if !skeleton_valid(s) {
        set_error(str("invalid skeleton handle ", s));
        return 0;
    }
    if !clip_valid(ca) {
        set_error(str("invalid clip handle ", ca));
        return 0;
    }
    if !clip_valid(cb) {
        set_error(str("invalid clip handle ", cb));
        return 0;
    }
    if is_nan(duration) || duration < 0.0 {
        set_error(str("crossfade duration must be >= 0"));
        return 0;
    }
    var x = Crossfade {
        skel:   s, clip_a: ca, clip_b: cb, time_a: 0.0, time_b: 0.0,
        weight: 0.0, duration: duration,
    };
    var slot: i64 = -1;
    for i in 0..g_crossfades.len {
        if g_crossfades[i].skel == 0 { slot = i; break; }
    }
    if slot >= 0 {
        g_crossfades[slot] = x;
    } else {
        g_crossfades.push(x);
        slot = g_crossfades.len - 1;
    }
    return (slot + 1) as u32;
}

/// Free a crossfade slot. False + last_error() on an invalid handle;
/// the slot is reusable.
/// Example:
///     var xf: u32 = 0;   // a crossfade handle
///     anim::crossfade_delete(xf);
fn crossfade_delete(xf: u32) -> bool {
    if !crossfade_valid(xf) {
        set_error(str("invalid crossfade handle ", xf));
        return false;
    }
    let slot = (xf - 1) as i64;
    g_crossfades[slot].skel = 0;
    g_crossfades[slot].clip_a = 0;
    g_crossfades[slot].clip_b = 0;
    return true;
}

/// Advance the crossfade by `dt` seconds: both playheads move by dt
/// (each clamped into its clip's [0, duration]; negative dt plays the
/// fade backward), and the weight ramps by dt / duration, clamped to
/// [0, 1] (duration 0 with dt >= 0 jumps to 1). Both clips keep
/// advancing after the fade completes — clip B becomes the current
/// animation. False + last_error() on an invalid handle or non-finite
/// dt.
/// Example:
///     var xf: u32 = 0;   // a crossfade handle
///     anim::crossfade_update(xf, 0.016);
fn crossfade_update(xf: u32, dt: f32) -> bool {
    if !crossfade_valid(xf) {
        set_error(str("invalid crossfade handle ", xf));
        return false;
    }
    if is_nan(dt) || is_inf(dt) {
        set_error(str("crossfade dt is not a finite number"));
        return false;
    }
    let slot = (xf - 1) as i64;
    var x = g_crossfades[slot];
    var ta = x.time_a + dt;
    let da = g_clips[(x.clip_a - 1) as i64].duration;
    if ta < 0.0 { ta = 0.0; }
    if ta > da { ta = da; }
    var tb = x.time_b + dt;
    let db = g_clips[(x.clip_b - 1) as i64].duration;
    if tb < 0.0 { tb = 0.0; }
    if tb > db { tb = db; }
    var w = x.weight;
    if x.duration <= 0.0 {
        if dt >= 0.0 { w = 1.0; }
    } else {
        w = w + dt / x.duration;
    }
    if w < 0.0 { w = 0.0; }
    if w > 1.0 { w = 1.0; }
    x.time_a = ta;
    x.time_b = tb;
    x.weight = w;
    g_crossfades[slot] = x;
    return true;
}

/// Set the blend weight directly (clamped to [0, 1]) — the handle the
/// state machine's blend-in/out transitions ride (M3-T5). False +
/// last_error() on an invalid handle or a non-finite weight.
/// Example:
///     var xf: u32 = 0;   // a crossfade handle
///     anim::crossfade_set_weight(xf, 0.5);
fn crossfade_set_weight(xf: u32, w: f32) -> bool {
    if !crossfade_valid(xf) {
        set_error(str("invalid crossfade handle ", xf));
        return false;
    }
    if is_nan(w) || is_inf(w) {
        set_error(str("crossfade weight is not a finite number"));
        return false;
    }
    var t = w;
    if t < 0.0 { t = 0.0; }
    if t > 1.0 { t = 1.0; }
    g_crossfades[(xf - 1) as i64].weight = t;
    return true;
}

/// The blend weight toward clip B: 0 = fully A, 1 = fully B (-1.0 for
/// an invalid handle).
/// Example:
///     var xf: u32 = 0;   // a crossfade handle
///     let w = anim::crossfade_weight(xf);
fn crossfade_weight(xf: u32) -> f32 {
    if !crossfade_valid(xf) { return -1.0; }
    return g_crossfades[(xf - 1) as i64].weight;
}

/// True when the fade has reached clip B (weight >= 1); false for an
/// invalid handle.
/// Example:
///     var xf: u32 = 0;   // a crossfade handle
///     let done = anim::crossfade_done(xf);
fn crossfade_done(xf: u32) -> bool {
    if !crossfade_valid(xf) { return false; }
    return g_crossfades[(xf - 1) as i64].weight >= 1.0;
}

/// A playhead's time: `which` 0 = clip A, 1 = clip B (-1.0 for an
/// invalid handle / bad `which`).
/// Example:
///     var xf: u32 = 0;   // a crossfade handle
///     var which: i32 = 0;
///     let t = anim::crossfade_time(xf, which);
fn crossfade_time(xf: u32, which: i32) -> f32 {
    if !crossfade_valid(xf) || which < 0 || which > 1 { return -1.0; }
    let x = g_crossfades[(xf - 1) as i64];
    return if which == 0 { x.time_a } else { x.time_b };
}

/// A bound clip: `which` 0 = A, 1 = B (0 for an invalid handle / bad
/// `which`).
/// Example:
///     var xf: u32 = 0;   // a crossfade handle
///     var which: i32 = 0;
///     let c = anim::crossfade_clip(xf, which);
fn crossfade_clip(xf: u32, which: i32) -> u32 {
    if !crossfade_valid(xf) || which < 0 || which > 1 { return 0; }
    let x = g_crossfades[(xf - 1) as i64];
    return if which == 0 { x.clip_a } else { x.clip_b };
}

/// The bound skeleton (0 for an invalid handle).
/// Example:
///     var xf: u32 = 0;   // a crossfade handle
///     let s = anim::crossfade_skeleton(xf);
fn crossfade_skeleton(xf: u32) -> u32 {
    if !crossfade_valid(xf) { return 0; }
    return g_crossfades[(xf - 1) as i64].skel;
}

/// The ramp duration in seconds (0.0 for an invalid handle).
/// Example:
///     var xf: u32 = 0;   // a crossfade handle
///     let d = anim::crossfade_duration(xf);
fn crossfade_duration(xf: u32) -> f32 {
    if !crossfade_valid(xf) { return 0.0; }
    return g_crossfades[(xf - 1) as i64].duration;
}

/// The mixed pose at the current playheads and weight: pose_mix of
/// pose_at(A, time_a) and pose_at(B, time_b). Empty on failure (the
/// pose_mix/pose_at errors).
/// Example:
///     var xf: u32 = 0;   // a crossfade handle
///     var skel: u32 = 0;   // a skeleton handle
///     var dt: f32 = 0.016;
///     var pal: f32[>..] = [];
///     anim::crossfade_update(xf, dt);
///     var pose = anim::crossfade_pose(xf);
///     anim::skeleton_palette(skel, pose, pal);
fn crossfade_pose(xf: u32) -> f32[>..] {
    var empty: f32[>..] = [];
    if !crossfade_valid(xf) {
        set_error(str("invalid crossfade handle ", xf));
        return empty;
    }
    let x = g_crossfades[(xf - 1) as i64];
    let pa = pose_at(x.skel, x.clip_a, x.time_a);
    if pa.len == 0 { return empty; }
    let pb = pose_at(x.skel, x.clip_b, x.time_b);
    if pb.len == 0 { return empty; }
    return pose_mix(pa, pb, x.weight);
}

// === Animation state machine (M3-T5, R-ANIM-5) ===================================
//
// One machine per animated entity: states (named clip + loop + speed,
// each owning an internal playback), ordered transitions (the
// insertion order IS the priority), and per-frame evaluation
// (machine_update). At most ONE transition fires per update — the
// structural cycle guard: an always-true cycle alternates one step per
// frame instead of looping forever inside a single update. A blended
// transition rides an internal crossfade (both clips restart from the
// top for the fade — the state machine's clips are not synced); the
// incoming state's playback starts with the fade so the two stay in
// step. Posted events (machine_post_event) live until the next update;
// marker events stay reachable through machine_state_playback's
// drain_events (the scene-bus routing is M3-T7).

/// True when `m` names a live machine slot (handle = slot + 1). Slots
/// freed by machine_delete are reused, so a stale handle may name a
/// NEW instance — delete machines you're done with.
/// Example:
///     var m: u32 = 0;   // a machine handle
///     let ok = anim::machine_valid(m);
fn machine_valid(m: u32) -> bool {
    if m < 1 || m > g_machines.len { return false; }
    return g_machines[(m - 1) as i64].skel != 0;
}

/// Create an empty machine on skeleton `s`: no states, no transitions,
/// not started. Add states/transitions, set the entry (machine_set_
/// entry), then machine_start. 0 + last_error() on an invalid
/// skeleton. Freed slots are reused.
/// Example:
///     var skel: u32 = 0;   // a skeleton handle
///     var idle_clip: u32 = 0;   // a clip handle
///     var m = anim::machine_new(skel);
///     var idle = anim::machine_add_state(m, "idle", idle_clip, anim::LOOP_WRAP, 1.0);
///     anim::machine_set_entry(m, idle);
///     anim::machine_start(m);
fn machine_new(s: u32) -> u32 {
    if !skeleton_valid(s) {
        set_error(str("invalid skeleton handle ", s));
        return 0;
    }
    var mac = AnimMachine {
        skel:      s, entry: -1, current: -1,
        state_off: g_anim_states.len, trans_off: g_anim_trans.len,
    };
    var slot: i64 = -1;
    for i in 0..g_machines.len {
        if g_machines[i].skel == 0 { slot = i; break; }
    }
    if slot >= 0 {
        g_machines[slot] = mac;
    } else {
        g_machines.push(mac);
        slot = g_machines.len - 1;
    }
    return (slot + 1) as u32;
}

/// Free a machine: its state playbacks and any active blend go with
/// it (the state/transition definitions stay in the append-only arena
/// — harmless, the process-lifetime bump pattern). False +
/// last_error() on an invalid handle; the slot is reusable.
/// Example:
///     var m: u32 = 0;   // a machine handle
///     anim::machine_delete(m);
fn machine_delete(m: u32) -> bool {
    if !machine_valid(m) {
        set_error(str("invalid machine handle ", m));
        return false;
    }
    let slot = (m - 1) as i64;
    let mac = g_machines[slot];
    for i in 0..mac.state_count {
        let st = g_anim_states[mac.state_off + i];
        playback_delete(st.playback);
    }
    if mac.xfade != 0 { crossfade_delete(mac.xfade); }
    // Drop any pending events (they belong to the freed slot).
    var kept: MEvent[>..] = [];
    for i in 0..g_machine_events.len {
        if g_machine_events[i].machine != (m - 1) as i32 {
            kept.push(g_machine_events[i]);
        }
    }
    g_machine_events = copy(kept);
    g_machines[slot].skel = 0;
    g_machines[slot].entry = -1;
    g_machines[slot].current = -1;
    g_machines[slot].state_count = 0;
    g_machines[slot].trans_count = 0;
    g_machines[slot].xfade = 0;
    return true;
}

/// Add a state: the named clip with `loop_mode` and playback `speed`.
/// Returns the state index (0-based, insertion order) or -1 +
/// last_error() on an invalid handle, an empty name, an unknown loop
/// mode, a non-finite speed, or an invalid clip.
/// Example:
///     var m: u32 = 0;   // a machine handle
///     var run_clip: u32 = 0;   // a clip handle
///     var run = anim::machine_add_state(m, "run", run_clip, anim::LOOP_WRAP, 1.5);
fn machine_add_state(m: u32, name: const u8[:], clip: u32,
                     loop_mode: i32, speed: f32) -> i32 {
    if !machine_valid(m) {
        set_error(str("invalid machine handle ", m));
        return -1;
    }
    if name.len == 0 {
        set_error(str("state name is empty"));
        return -1;
    }
    if !clip_valid(clip) {
        set_error(str("invalid clip handle ", clip));
        return -1;
    }
    if loop_mode != LOOP_ONCE && loop_mode != LOOP_WRAP
        && loop_mode != LOOP_PINGPONG {
        set_error(str("unknown loop mode ", loop_mode));
        return -1;
    }
    if is_nan(speed) || is_inf(speed) {
        set_error(str("state speed must be a finite number"));
        return -1;
    }
    let slot = (m - 1) as i64;
    let mac = g_machines[slot];
    // The state's internal playback (both handles are live, so the
    // creation cannot fail).
    let pb = playback_new(mac.skel, clip);
    playback_set_loop(pb, loop_mode);
    playback_set_speed(pb, speed);
    // The name into the blob arena, NUL-terminated (the established
    // joint/marker name pattern; names are immutable, so the copied
    // states' name_off values stay valid).
    let name_off = g_anim_names.len;
    for i in 0..name.len { g_anim_names.push(name[i]); }
    g_anim_names.push(0);
    // Copy the machine's state run to the arena tail, then append —
    // the append-only pattern (Goose forbids resizable fields in
    // array-element structs; same as clip markers; adds are
    // author-time, so the copy is negligible). Without it, interleaved
    // construction across machines would interleave their runs.
    let base = g_anim_states.len;
    for i in 0..mac.state_count {
        let st = g_anim_states[mac.state_off + i];
        g_anim_states.push(st);
    }
    g_anim_states.push(AnimState {
        name_off: name_off, clip: clip, loop_mode: loop_mode,
        speed:    speed, playback: pb,
    });
    // The return is the MACHINE-LOCAL index (0-based within this
    // machine's run — the editor iterates states as 0..count).
    let idx = mac.state_count;
    g_machines[slot].state_off = base;
    g_machines[slot].state_count = idx + 1;
    return idx;
}

/// Set the entry state (the state machine_start enters). True on
/// success; false + last_error() on an invalid handle or state index.
/// Example:
///     var m: u32 = 0;   // a machine handle
///     anim::machine_set_entry(m, 0);
fn machine_set_entry(m: u32, state: i32) -> bool {
    if !machine_valid(m) {
        set_error(str("invalid machine handle ", m));
        return false;
    }
    let mac = g_machines[(m - 1) as i64];
    if state < 0 || state >= mac.state_count {
        set_error(str("state index out of range ", state));
        return false;
    }
    g_machines[(m - 1) as i64].entry = state;
    return true;
}

/// Add a transition from `from` (or -1 = ANY state) to `to`, firing
/// when `cond` holds (COND_ANY/TIMER/SPEED/SLOW/EVENT; `threshold` is
/// the TIMER/SPEED/SLOW parameter, `event` the COND_EVENT id),
/// blending over `blend` seconds (0 = immediate). Returns the
/// transition index (insertion order = priority) or -1 + last_error()
/// on an invalid handle, state, condition, or non-finite/negative
/// parameter.
/// Example:
///     var m: u32 = 0;   // a machine handle
///     var idle: i32 = 0;   // state indices
///     var run: i32 = 0;
///     anim::machine_add_transition(m, idle, run, anim::COND_SPEED,
///                                  0.5, 0, 0.25);
fn machine_add_transition(m: u32, from: i32, to: i32, cond: i32,
                          threshold: f32, event: i32, blend: f32) -> i32 {
    if !machine_valid(m) {
        set_error(str("invalid machine handle ", m));
        return -1;
    }
    let mac = g_machines[(m - 1) as i64];
    if from != -1 && (from < 0 || from >= mac.state_count) {
        set_error(str("transition source out of range ", from));
        return -1;
    }
    if to < 0 || to >= mac.state_count {
        set_error(str("transition target out of range ", to));
        return -1;
    }
    if cond != COND_ANY && cond != COND_TIMER && cond != COND_SPEED
        && cond != COND_SLOW && cond != COND_EVENT {
        set_error(str("unknown condition ", cond));
        return -1;
    }
    if is_nan(threshold) || is_inf(threshold) {
        set_error(str("transition threshold must be a finite number"));
        return -1;
    }
    if is_nan(blend) || is_inf(blend) || blend < 0.0 {
        set_error(str("transition blend must be >= 0"));
        return -1;
    }
    let slot = (m - 1) as i64;
    let mac = g_machines[slot];
    // Copy the machine's transition run to the arena tail, then
    // append (the append-only pattern — machine_add_state's note).
    let base = g_anim_trans.len;
    for i in 0..mac.trans_count {
        let tr = g_anim_trans[mac.trans_off + i];
        g_anim_trans.push(tr);
    }
    g_anim_trans.push(AnimTransition {
        from:  from, to: to, cond: cond, threshold: threshold,
        event: event, blend: blend,
    });
    // The return is the MACHINE-LOCAL index (insertion order =
    // priority).
    let idx = mac.trans_count;
    g_machines[slot].trans_off = base;
    g_machines[slot].trans_count = idx + 1;
    return idx;
}

/// Start (or restart) the machine: enter the entry state — its
/// playback restarts from the top, any active blend is dropped,
/// pending events cleared. False + last_error() on an invalid handle
/// or no entry state set.
/// Example:
///     var m: u32 = 0;   // a machine handle
///     anim::machine_start(m);
fn machine_start(m: u32) -> bool {
    if !machine_valid(m) {
        set_error(str("invalid machine handle ", m));
        return false;
    }
    let slot = (m - 1) as i64;
    var mac = g_machines[slot];
    if mac.entry < 0 || mac.entry >= mac.state_count {
        set_error(str("machine has no entry state"));
        return false;
    }
    if mac.current >= 0 {
        playback_stop(g_anim_states[mac.state_off + mac.current].playback);
    }
    if mac.xfade != 0 {
        crossfade_delete(mac.xfade);
        mac.xfade = 0;
    }
    var kept: MEvent[>..] = [];
    for i in 0..g_machine_events.len {
        if g_machine_events[i].machine != (m - 1) as i32 {
            kept.push(g_machine_events[i]);
        }
    }
    g_machine_events = copy(kept);
    let st = g_anim_states[mac.state_off + mac.entry];
    playback_seek(st.playback, 0.0);
    playback_play(st.playback);
    mac.current = mac.entry;
    mac.state_time = 0.0;
    g_machines[slot] = mac;
    return true;
}

/// Post an event id for the next update: COND_EVENT transitions whose
/// `event` matches fire on the next machine_update (events live only
/// until then, fired or not). False + last_error() on an invalid
/// handle.
/// Example:
///     var m: u32 = 0;   // a machine handle
///     anim::machine_post_event(m, 7); // "attack" fired
fn machine_post_event(m: u32, id: i32) -> bool {
    if !machine_valid(m) {
        set_error(str("invalid machine handle ", m));
        return false;
    }
    g_machine_events.push(MEvent { machine: (m - 1) as i32, id: id });
    return true;
}

/// The per-frame evaluation: advance the state clock and the current
/// state's playback, advance (and drop when complete) an active blend,
/// then evaluate the transitions in insertion order — the first whose
/// condition holds fires (at most ONE per update: the cycle guard),
/// blending via an internal crossfade when its blend > 0 (the outgoing
/// state's playback stops; both clips restart from the top for the
/// fade). `speed` is the entity's normalized speed input (the
/// COND_SPEED/COND_SLOW parameter). Pending events are consumed.
/// False + last_error() on an invalid handle, non-finite dt/speed, or
/// a machine that has not started.
/// Example:
///     var m: u32 = 0;   // a machine handle
///     var move_speed: f32 = 1.0;
///     anim::machine_update(m, 1.0 / 60.0, move_speed);
fn machine_update(m: u32, dt: f32, speed: f32) -> bool {
    if !machine_valid(m) {
        set_error(str("invalid machine handle ", m));
        return false;
    }
    if !is_finite(dt) {
        set_error(str("dt is not a finite number"));
        return false;
    }
    if !is_finite(speed) {
        set_error(str("speed is not a finite number"));
        return false;
    }
    let slot = (m - 1) as i64;
    var mac = g_machines[slot];
    if mac.current < 0 {
        set_error(str("machine not started"));
        return false;
    }
    // The state clock + the current state's playback.
    mac.state_time = mac.state_time + dt;
    let cur = g_anim_states[mac.state_off + mac.current];
    playback_advance(cur.playback, dt);
    // An in-progress blend advances; a completed one is dropped.
    if mac.xfade != 0 {
        crossfade_update(mac.xfade, dt);
        if crossfade_done(mac.xfade) {
            crossfade_delete(mac.xfade);
            mac.xfade = 0;
        }
    }
    // Transitions in insertion order; the first match fires (the
    // cycle guard: exactly one transition per update, never a chain).
    var fired: i32 = -1;
    for ti in 0..mac.trans_count {
        let tr = g_anim_trans[mac.trans_off + ti];
        if tr.from != -1 && tr.from != mac.current { continue; }
        var hit = false;
        if tr.cond == COND_ANY {
            hit = true;
        } else if tr.cond == COND_TIMER {
            hit = mac.state_time >= tr.threshold;
        } else if tr.cond == COND_SPEED {
            hit = speed >= tr.threshold;
        } else if tr.cond == COND_SLOW {
            hit = speed < tr.threshold;
        } else if tr.cond == COND_EVENT {
            for ei in 0..g_machine_events.len {
                if g_machine_events[ei].machine == (m - 1) as i32
                    && g_machine_events[ei].id == tr.event {
                    hit = true;
                    break;
                }
            }
        }
        if hit { fired = ti; break; }
    }
    if fired >= 0 {
        let tr = g_anim_trans[mac.trans_off + fired];
        let old = g_anim_states[mac.state_off + mac.current];
        playback_stop(old.playback);
        if mac.xfade != 0 {
            crossfade_delete(mac.xfade);
            mac.xfade = 0;
        }
        let nxt = g_anim_states[mac.state_off + tr.to];
        if tr.blend > 0.0 {
            // Both handles are live, so the creation cannot fail; a 0
            // would degrade to an immediate switch.
            mac.xfade = crossfade_new(mac.skel, old.clip, nxt.clip, tr.blend);
        }
        // The incoming state restarts from the top, in step with the
        // blend (which also starts now and advances next update).
        playback_seek(nxt.playback, 0.0);
        playback_play(nxt.playback);
        mac.current = tr.to;
        mac.state_time = 0.0;
    }
    // Consume this machine's pending events (fired or not).
    var kept: MEvent[>..] = [];
    for i in 0..g_machine_events.len {
        if g_machine_events[i].machine != (m - 1) as i32 {
            kept.push(g_machine_events[i]);
        }
    }
    g_machine_events = copy(kept);
    g_machines[slot] = mac;
    return true;
}

/// The current state index (-1 for an invalid handle or a machine
/// that has not started).
/// Example:
///     var m: u32 = 0;   // a machine handle
///     let st = anim::machine_state(m);
fn machine_state(m: u32) -> i32 {
    if !machine_valid(m) { return -1; }
    return g_machines[(m - 1) as i64].current;
}

/// Seconds the current state has been current (-1.0 for an invalid
/// handle; the clock resets on every transition and machine_start).
/// Example:
///     var m: u32 = 0;   // a machine handle
///     let t = anim::machine_state_time(m);
fn machine_state_time(m: u32) -> f32 {
    if !machine_valid(m) { return -1.0; }
    return g_machines[(m - 1) as i64].state_time;
}

/// The entry state index (-1 when unset / invalid handle).
/// Example:
///     var m: u32 = 0;   // a machine handle
///     let e = anim::machine_entry(m);
fn machine_entry(m: u32) -> i32 {
    if !machine_valid(m) { return -1; }
    return g_machines[(m - 1) as i64].entry;
}

/// The state count (-1 for an invalid handle).
/// Example:
///     var m: u32 = 0;   // a machine handle
///     let n = anim::machine_state_count(m);
fn machine_state_count(m: u32) -> i32 {
    if !machine_valid(m) { return -1; }
    return g_machines[(m - 1) as i64].state_count;
}

/// A state's name (empty for an invalid handle/index).
/// Example:
///     var m: u32 = 0;   // a machine handle
///     var i: i32 = 0;
///     let n = anim::machine_state_name(m, i);
fn machine_state_name(m: u32, i: i32) -> u8[>..] {
    var out: u8[>..] = [];
    if !machine_valid(m) || i < 0 { return out; }
    let mac = g_machines[(m - 1) as i64];
    if i >= mac.state_count { return out; }
    let st = g_anim_states[mac.state_off + i];
    var at = st.name_off;
    while at < g_anim_names.len && g_anim_names[at] != 0 {
        out.push(g_anim_names[at]);
        at += 1;
    }
    return out;
}

/// A state's clip handle (0 for an invalid handle/index).
/// Example:
///     var m: u32 = 0;   // a machine handle
///     var i: i32 = 0;
///     let c = anim::machine_state_clip(m, i);
fn machine_state_clip(m: u32, i: i32) -> u32 {
    if !machine_valid(m) || i < 0 { return 0; }
    let mac = g_machines[(m - 1) as i64];
    if i >= mac.state_count { return 0; }
    return g_anim_states[mac.state_off + i].clip;
}

/// A state's loop mode (-1 for an invalid handle/index).
/// Example:
///     var m: u32 = 0;   // a machine handle
///     var i: i32 = 0;
///     let l = anim::machine_state_loop(m, i);
fn machine_state_loop(m: u32, i: i32) -> i32 {
    if !machine_valid(m) || i < 0 { return -1; }
    let mac = g_machines[(m - 1) as i64];
    if i >= mac.state_count { return -1; }
    return g_anim_states[mac.state_off + i].loop_mode;
}

/// A state's playback speed (-1.0 for an invalid handle/index).
/// Example:
///     var m: u32 = 0;   // a machine handle
///     var i: i32 = 0;
///     let s = anim::machine_state_speed(m, i);
fn machine_state_speed(m: u32, i: i32) -> f32 {
    if !machine_valid(m) || i < 0 { return -1.0; }
    let mac = g_machines[(m - 1) as i64];
    if i >= mac.state_count { return -1.0; }
    return g_anim_states[mac.state_off + i].speed;
}

/// A state's internal playback handle (0 for an invalid handle/index)
/// — the marker-event channel: playback_drain_events on it yields the
/// clip's fired markers (the scene-bus routing is M3-T7).
/// Example:
///     var m: u32 = 0;   // a machine handle
///     var i: i32 = 0;
///     let pb = anim::machine_state_playback(m, i);
fn machine_state_playback(m: u32, i: i32) -> u32 {
    if !machine_valid(m) || i < 0 { return 0; }
    let mac = g_machines[(m - 1) as i64];
    if i >= mac.state_count { return 0; }
    return g_anim_states[mac.state_off + i].playback;
}

/// The transition count (-1 for an invalid handle).
/// Example:
///     var m: u32 = 0;   // a machine handle
///     let n = anim::machine_transition_count(m);
fn machine_transition_count(m: u32) -> i32 {
    if !machine_valid(m) { return -1; }
    return g_machines[(m - 1) as i64].trans_count;
}

/// Transition `i` as plain data (zeroed for an invalid handle/index —
/// the editor reads definitions back through this).
/// Example:
///     var m: u32 = 0;   // a machine handle
///     var i: i32 = 0;
///     let tr = anim::machine_transition(m, i);
fn machine_transition(m: u32, i: i32) -> AnimTransition {
    var zero = AnimTransition { from: -1 };
    if !machine_valid(m) || i < 0 { return zero; }
    let mac = g_machines[(m - 1) as i64];
    if i >= mac.trans_count { return zero; }
    return g_anim_trans[mac.trans_off + i];
}

/// The bound skeleton (0 for an invalid handle).
/// Example:
///     var m: u32 = 0;   // a machine handle
///     let s = anim::machine_skeleton(m);
fn machine_skeleton(m: u32) -> u32 {
    if !machine_valid(m) { return 0; }
    return g_machines[(m - 1) as i64].skel;
}

/// The current pose (the pose_at layout): the active blend's mixed
/// pose while a transition's crossfade runs, else the current state's
/// playback pose. Empty + last_error() on an invalid handle or a
/// machine that has not started.
/// Example:
///     var m: u32 = 0;   // a machine handle
///     var skel: u32 = 0;   // a skeleton handle
///     var dt: f32 = 0.016;
///     var speed: f32 = 1.0;
///     var pal: f32[>..] = [];
///     anim::machine_update(m, dt, speed);
///     var pose = anim::machine_pose(m);
///     anim::skeleton_palette(skel, pose, pal);
fn machine_pose(m: u32) -> f32[>..] {
    var empty: f32[>..] = [];
    if !machine_valid(m) {
        set_error(str("invalid machine handle ", m));
        return empty;
    }
    let mac = g_machines[(m - 1) as i64];
    if mac.current < 0 {
        set_error(str("machine not started"));
        return empty;
    }
    if mac.xfade != 0 { return crossfade_pose(mac.xfade); }
    let st = g_anim_states[mac.state_off + mac.current];
    return playback_pose(st.playback);
}
