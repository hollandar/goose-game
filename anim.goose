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
// Storage follows scene.goose's arena pattern: append-only module
// arrays, 1-based handles (0 = invalid), accessors hand out owned
// copies. There is deliberately no destroy API — skeletons and clips
// are shared content (R-ANIM-6) that outlives a play cycle, and the
// arenas only grow; a failed load may leave pool space behind, which
// is harmless (the arena is the process-lifetime bump allocator).
namespace anim;

import assets;   // glTF descriptor queries (M1-T3 layer)

/// Module name, for import verification and diagnostics.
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
    name_off:    i64 = 0,   // g_names run start (NUL-terminated blob)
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
    // triples it — evaluation is M3-T3)
    time_off:  i64 = 0,   // g_times run start (key_count floats)
    value_off: i64 = 0,   // g_values run start (key_count * comp floats)
}

/// One animation clip: its tracks plus the max key time over all of
/// them (0.0 for an empty clip). Track runs live in g_tracks; the
/// keyframe floats live in the g_times/g_values pools.
struct Clip {
    track_count: i32 = 0,
    duration:    f32 = 0.0,
    track_off:   i64 = 0,   // g_tracks run start
}

// === Arenas (append-only; scene.goose pattern) =================================

var g_skeletons:   Skeleton[>..] = [];
var g_joint_nodes: i32[>..]      = []; // glTF node index per joint (-1 = none)
var g_parents:     i32[>..]      = []; // parent joint index per joint (-1 = root)
var g_ibms:        f32[>..]      = []; // inverse bind matrices, 16 floats each
var g_names:       u8[>..]       = []; // NUL-terminated joint names, concatenated
var g_clips:       Clip[>..]     = [];
var g_tracks:      Track[>..]    = [];
var g_times:       f32[>..]      = []; // keyframe times, per-track runs
var g_values:      f32[>..]      = []; // keyframe values, per-track runs
var g_last_error:  u8[>..]       = [];

/// The last failure reason (empty when the last call succeeded).
fn last_error() -> u8[>..] {
    var out: u8[>..] = [];
    for i in 0..g_last_error.len { out.push(g_last_error[i]); }
    return out;
}

fn set_error(msg: const u8[:]) {
    g_last_error.resize(0, 0);
    for i in 0..msg.len { g_last_error.push(msg[i]); }
}

// === Validation (M3-T1: orphan joints, missing IBMs -> error) ==================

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

/// Build a skeleton from parts (copied into the arena). The canonical
/// constructor + validator — see skel_validate for the rules. `names`
/// is joint_count NUL-terminated names concatenated ("Hip\0Spine\0");
/// `nodes` carries the source glTF node index per joint (-1 = none:
/// procedural rigs have no node provenance; skinning binds by joint
/// index either way, M3-T2). Returns the skeleton handle (0 = failure;
/// last_error() has the reason).
/// Example:
///     var parents: i32[>..] = []; parents.push(-1); parents.push(0);
///     var h = anim::skeleton_build(2, parents, ibms, "Hip\0Spine\0",
///                                  nodes);
fn skeleton_build(joint_count: i32, parents: i32[:], ibms: f32[:],
                  names: const u8[:], nodes: i32[:]) -> u32 {
    if !skel_validate(joint_count, parents, ibms, names) { return 0; }
    if nodes.len != joint_count {
        set_error(str("nodes length ", nodes.len, " != joint count ", joint_count));
        return 0;
    }
    var skel = Skeleton {
        joint_count: joint_count,
        node_off:    g_joint_nodes.len,
        parent_off:  g_parents.len,
        ibm_off:     g_ibms.len,
        name_off:    g_names.len,
    };
    for i in 0..nodes.len { g_joint_nodes.push(nodes[i]); }
    for i in 0..parents.len { g_parents.push(parents[i]); }
    for i in 0..ibms.len { g_ibms.push(ibms[i]); }
    for i in 0..names.len { g_names.push(names[i]); }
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
/// handle (0 = failure; last_error() has the reason).
/// Example:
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
    return skeleton_build(joint_count, parents, ibms, names, nodes);
}

// === Skeleton accessors =========================================================

/// True when `s` names a live skeleton (handle = arena slot + 1).
fn skeleton_valid(s: u32) -> bool {
    return s >= 1 && (s - 1) < g_skeletons.len;
}

/// Joint count (-1 for an invalid handle).
fn skeleton_joint_count(s: u32) -> i32 {
    if !skeleton_valid(s) { return -1; }
    return g_skeletons[(s - 1) as i64].joint_count;
}

/// The glTF node index a joint came from (-1 invalid/out of range or a
/// procedural rig; provenance for bind-pose work, M3-T2).
fn skeleton_joint_node(s: u32, j: i32) -> i32 {
    if !skeleton_valid(s) || j < 0 { return -1; }
    let skel = g_skeletons[(s - 1) as i64];
    if j >= skel.joint_count { return -1; }
    return g_joint_nodes[skel.node_off + j];
}

/// Parent joint index (-1 = root, or an invalid handle/index — check
/// skeleton_valid + skeleton_joint_count first to tell them apart).
fn skeleton_parent(s: u32, j: i32) -> i32 {
    if !skeleton_valid(s) || j < 0 { return -1; }
    let skel = g_skeletons[(s - 1) as i64];
    if j >= skel.joint_count { return -1; }
    return g_parents[skel.parent_off + j];
}

/// Joint name (empty for an invalid handle/index).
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

/// Inverse bind matrix, 16 floats column-major (empty for an invalid
/// handle/index).
fn skeleton_ibm(s: u32, j: i32) -> f32[>..] {
    var out: f32[>..] = [];
    if !skeleton_valid(s) || j < 0 { return out; }
    let skel = g_skeletons[(s - 1) as i64];
    if j >= skel.joint_count { return out; }
    out.resize(16, 0.0);
    for i in 0..16 { out[i] = g_ibms[skel.ibm_off + j * 16 + i]; }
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
    for i in 0..tracks.len { g_tracks.push(tracks[i]); }
    for i in 0..times_pool.len { g_times.push(times_pool[i]); }
    for i in 0..values_pool.len { g_values.push(values_pool[i]); }
    var clip = Clip {
        track_count: chan_count,
        duration:    duration,
        track_off:   g_tracks.len - tracks.len,
    };
    g_clips.push(clip);
    return g_clips.len as u32;
}

// === Clip accessors =============================================================

/// True when `c` names a live clip (handle = arena slot + 1).
fn clip_valid(c: u32) -> bool {
    return c >= 1 && (c - 1) < g_clips.len;
}

/// Track count (-1 for an invalid handle).
fn clip_track_count(c: u32) -> i32 {
    if !clip_valid(c) { return -1; }
    return g_clips[(c - 1) as i64].track_count;
}

/// Clip duration in seconds: the max key time over all tracks (0.0 for
/// an invalid handle or an empty clip).
fn clip_duration(c: u32) -> f32 {
    if !clip_valid(c) { return 0.0; }
    return g_clips[(c - 1) as i64].duration;
}

/// Track metadata (an invalid handle/index yields the default Track —
/// joint = -1; check clip_track_count first).
fn clip_track(c: u32, t: i32) -> Track {
    if !clip_valid(c) || t < 0 { return Track { .. }; }
    let clip = g_clips[(c - 1) as i64];
    if t >= clip.track_count { return Track { .. }; }
    return g_tracks[clip.track_off + t];
}

/// Keyframe times of one track, key_count floats (empty for an invalid
/// handle/index).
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
