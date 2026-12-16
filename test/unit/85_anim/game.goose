// M3-T1 unit: skeleton & clip import (R-ANIM-1). Pure CPU — anim.glb
// embedded (embed_file, no cwd dependency) through gltf_load_mem: bone
// count/names/parent structure/IBMs and the clip's track count,
// duration and keyframes match the generator's ground truth
// (tools/gen_anim_fixtures.py documents every value). The badrig
// fixtures fail cleanly: a joint detached from the scene graph is an
// orphan (engine validation), a short IBM accessor is rejected by the
// C loader. Plus skeleton_build's structural rules (orphan parent,
// cycle, missing IBM, truncated names) and bad-handle accessors.
import engine from "../../..";
import engine.anim;
import engine.assets;
import std;

// (embed_file paths are relative to this file's directory.)
const ANIM:   const u8[:] = embed_file("../../../test/fixtures/gltf/anim.glb");
const ORPHAN: const u8[:] =
    embed_file("../../../test/fixtures/gltf/badrig/orphan_joint.glb");
const SHORT_IBM: const u8[:] =
    embed_file("../../../test/fixtures/gltf/badrig/short_ibm.glb");

fn check(name: const u8[:], ok: bool) {
    if !ok {
        print("FAIL ", name);
        exit(1);
    }
}

fn eq(a: u8[:], b: const u8[:]) -> bool {
    if a.len != b.len { return false; }
    for i in 0..a.len {
        if a[i] != b[i] { return false; }
    }
    return true;
}

// f32 compare with slack (the fixture's rotation quaternion uses a
// rounded sin/cos 45deg; everything else is exact in binary).
fn near(a: f32, b: f32) -> bool {
    let d = a - b;
    if d < 0.0 { return -d < 1e-6; }
    return d < 1e-6;
}

fn contains(hay: const u8[:], needle: const u8[:]) -> bool {
    if needle.len > hay.len { return false; }
    for i in 0..hay.len - needle.len + 1 {
        var hit = true;
        for k in 0..needle.len {
            if hay[i + k] != needle[k] { hit = false; break; }
        }
        if hit { return true; }
    }
    return false;
}

// Two identity IBM matrices (32 floats, column-major) for build tests.
fn ident2() -> f32[>..] {
    var m: f32[>..] = [];
    for i in 0..2 {
        m.push(1.0); m.push(0.0); m.push(0.0); m.push(0.0);
        m.push(0.0); m.push(1.0); m.push(0.0); m.push(0.0);
        m.push(0.0); m.push(0.0); m.push(1.0); m.push(0.0);
        m.push(0.0); m.push(0.0); m.push(0.0); m.push(1.0);
    }
    return m;
}

fn main() {
    var doc = assets::gltf_load_mem(ANIM);
    check("load anim.glb", doc.handle != 0);

    // --- skeleton: ground truth -------------------------------------------------
    var skel = anim::skeleton_load(doc, 0);
    check("skeleton_load", skel != 0 && anim::skeleton_valid(skel));
    check("bone count", anim::skeleton_joint_count(skel) == 5);
    check("bone names",
        eq(anim::skeleton_joint_name(skel, 0), "Hip")
        && eq(anim::skeleton_joint_name(skel, 1), "Spine")
        && eq(anim::skeleton_joint_name(skel, 2), "Head")
        && eq(anim::skeleton_joint_name(skel, 3), "L_Wing")
        && eq(anim::skeleton_joint_name(skel, 4), "L_WingTip"));
    // Hip is the root; Spine hangs off Hip; Head off Spine; the wing
    // branch (L_Wing, L_WingTip) hangs off Hip again.
    check("parent structure",
        anim::skeleton_parent(skel, 0) == -1
        && anim::skeleton_parent(skel, 1) == 0
        && anim::skeleton_parent(skel, 2) == 1
        && anim::skeleton_parent(skel, 3) == 0
        && anim::skeleton_parent(skel, 4) == 3);
    check("joint nodes",
        anim::skeleton_joint_node(skel, 0) == 1
        && anim::skeleton_joint_node(skel, 1) == 2
        && anim::skeleton_joint_node(skel, 2) == 3
        && anim::skeleton_joint_node(skel, 3) == 4
        && anim::skeleton_joint_node(skel, 4) == 5);
    // IBMs: identity except joint 3 (L_Wing) = translation(1,2,3),
    // column-major so the translation lands in elements 12,13,14.
    var ibm0 = anim::skeleton_ibm(skel, 0);
    check("ibm identity", ibm0.len == 16
        && ibm0[0] == 1.0 && ibm0[5] == 1.0 && ibm0[10] == 1.0
        && ibm0[15] == 1.0
        && ibm0[1] == 0.0 && ibm0[4] == 0.0 && ibm0[12] == 0.0);
    var ibm3 = anim::skeleton_ibm(skel, 3);
    check("ibm translation", ibm3.len == 16
        && ibm3[0] == 1.0 && ibm3[5] == 1.0 && ibm3[10] == 1.0
        && ibm3[15] == 1.0
        && ibm3[12] == 1.0 && ibm3[13] == 2.0 && ibm3[14] == 3.0
        && ibm3[1] == 0.0 && ibm3[4] == 0.0 && ibm3[8] == 0.0);

    // --- clip: ground truth --------------------------------------------------------
    var clip = anim::clip_load(doc, 0, skel);
    check("clip_load", clip != 0 && anim::clip_valid(clip));
    check("track count", anim::clip_track_count(clip) == 4);
    check("duration", anim::clip_duration(clip) == 2.0);
    // ch0: Spine translation, LINEAR, times [0, 0.5, 1.0].
    var t0 = anim::clip_track(clip, 0);
    check("track0 meta", t0.joint == 1
        && t0.path == assets::PATH_TRANSLATION
        && t0.interp == assets::INTERP_LINEAR
        && t0.key_count == 3 && t0.comp == 3);
    var t0times = anim::clip_track_times(clip, 0);
    check("track0 times", t0times.len == 3
        && t0times[0] == 0.0 && t0times[1] == 0.5 && t0times[2] == 1.0);
    var t0vals = anim::clip_track_values(clip, 0);
    check("track0 values", t0vals.len == 9
        && t0vals[0] == 0.0 && t0vals[1] == 0.0 && t0vals[2] == 0.0
        && t0vals[3] == 0.0 && t0vals[4] == 1.0 && t0vals[5] == 0.0
        && t0vals[6] == 0.0 && t0vals[7] == 0.0 && t0vals[8] == 0.0);
    // ch1: Head rotation, LINEAR, times [0, 1.0], ~90 deg about Y.
    var t1 = anim::clip_track(clip, 1);
    check("track1 meta", t1.joint == 2
        && t1.path == assets::PATH_ROTATION
        && t1.interp == assets::INTERP_LINEAR
        && t1.key_count == 2 && t1.comp == 4);
    var t1times = anim::clip_track_times(clip, 1);
    check("track1 times", t1times.len == 2
        && t1times[0] == 0.0 && t1times[1] == 1.0);
    var t1vals = anim::clip_track_values(clip, 1);
    check("track1 values", t1vals.len == 8
        && t1vals[0] == 0.0 && t1vals[1] == 0.0 && t1vals[2] == 0.0
        && t1vals[3] == 1.0
        && t1vals[4] == 0.0 && near(t1vals[5], 0.7071068)
        && t1vals[6] == 0.0 && near(t1vals[7], 0.7071068));
    // ch2: Hip scale, STEP, times [0, 2.0].
    var t2 = anim::clip_track(clip, 2);
    check("track2 meta", t2.joint == 0
        && t2.path == assets::PATH_SCALE
        && t2.interp == assets::INTERP_STEP
        && t2.key_count == 2 && t2.comp == 3);
    var t2times = anim::clip_track_times(clip, 2);
    check("track2 times", t2times.len == 2
        && t2times[0] == 0.0 && t2times[1] == 2.0);
    var t2vals = anim::clip_track_values(clip, 2);
    check("track2 values", t2vals.len == 6
        && t2vals[0] == 1.0 && t2vals[1] == 1.0 && t2vals[2] == 1.0
        && t2vals[3] == 2.0 && t2vals[4] == 2.0 && t2vals[5] == 2.0);
    // ch3: Armature translation — Armature is NOT a joint, so the
    // track stays in the clip unbound (joint = -1; playback skips it).
    var t3 = anim::clip_track(clip, 3);
    check("track3 unbound", t3.joint == -1
        && t3.path == assets::PATH_TRANSLATION
        && t3.interp == assets::INTERP_LINEAR
        && t3.key_count == 2 && t3.comp == 3);
    var t3vals = anim::clip_track_values(clip, 3);
    check("track3 values", t3vals.len == 6
        && t3vals[0] == 0.0 && t3vals[3] == 3.0 && t3vals[5] == 0.0);

    // --- invalid fixtures: clean errors ---------------------------------------------
    // Orphan joint: the document parses fine at the C level (the joint
    // node exists, it is just detached from the scene graph), so the
    // engine's reachability check is what rejects it.
    var odoc = assets::gltf_load_mem(ORPHAN);
    check("orphan doc loads", odoc.handle != 0);
    check("orphan joint rejected", anim::skeleton_load(odoc, 0) == 0
        && contains(anim::last_error(), "orphan joint 4"));
    assets::gltf_destroy(odoc);
    // Short IBM: accessor count 3 < 5 joints — the C loader rejects the
    // document, so the failure lands before anim sees anything.
    var sdoc = assets::gltf_load_mem(SHORT_IBM);
    check("short ibm rejected", sdoc.handle == 0
        && assets::last_error().len > 0);

    // --- skeleton_build: structural validation ---------------------------------------
    var p2: i32[>..] = []; p2.push(-1); p2.push(0);
    var n2: i32[>..] = []; n2.push(-1); n2.push(-1);
    // Empty slices: no node provenance, no IBM pool, no bind matrices
    // (M3-T2's skeleton_build takes binds — empty = all-identity).
    var none_i: i32[>..] = [];
    var none_f: f32[>..] = [];
    check("build valid",
        anim::skeleton_build(2, p2, ident2(), "A\0B\0", n2, none_f) != 0);
    // Parent out of range -> orphan joint.
    var bad_p: i32[>..] = []; bad_p.push(0); bad_p.push(5);
    check("build orphan range",
        anim::skeleton_build(2, bad_p, ident2(), "A\0B\0", n2, none_f) == 0
        && contains(anim::last_error(), "orphan joint 1"));
    // Parent cycle (0 -> 1 -> 0) -> orphan joint.
    var cyc: i32[>..] = []; cyc.push(1); cyc.push(0);
    check("build cycle",
        anim::skeleton_build(2, cyc, ident2(), "A\0B\0", n2, none_f) == 0
        && contains(anim::last_error(), "cycle"));
    // IBM pool short of 16 floats per joint -> missing inverse bind matrix.
    var short_ibms: f32[>..] = [];
    for i in 0..24 { short_ibms.push(0.0); }
    check("build missing ibm",
        anim::skeleton_build(2, p2, short_ibms, "A\0B\0", n2, none_f) == 0
        && contains(anim::last_error(), "missing inverse bind matrix"));
    // Name blob without joint_count NUL-terminated names.
    check("build bad names",
        anim::skeleton_build(2, p2, ident2(), "A\0", n2, none_f) == 0
        && contains(anim::last_error(), "name blob truncated"));
    // Empty skeleton.
    check("build empty",
        anim::skeleton_build(0, none_i, none_f, "", none_i, none_f) == 0
        && contains(anim::last_error(), "no joints"));

    // --- bad handles / indices -----------------------------------------------------------
    check("invalid handles",
        !anim::skeleton_valid(0) && !anim::clip_valid(0)
        && anim::skeleton_joint_count(0) == -1
        && anim::clip_track_count(0) == -1
        && anim::clip_duration(0) == 0.0
        && anim::skeleton_ibm(0, 0).len == 0
        && anim::skeleton_joint_name(0, 0).len == 0
        && anim::clip_track_times(0, 0).len == 0
        && anim::clip_track_values(99, 0).len == 0
        && anim::clip_track(99, 0).joint == -1);
    check("out of range joints",
        anim::skeleton_parent(skel, 9) == -1
        && anim::skeleton_joint_name(skel, -1).len == 0
        && anim::skeleton_ibm(skel, 5).len == 0
        && anim::skeleton_joint_node(skel, 5) == -1);
    check("bad skin index", anim::skeleton_load(doc, 9) == 0
        && contains(anim::last_error(), "skin index"));
    check("clip needs skeleton", anim::clip_load(doc, 0, 0) == 0
        && contains(anim::last_error(), "invalid skeleton"));
    check("bad anim index", anim::clip_load(doc, 9, skel) == 0
        && contains(anim::last_error(), "animation index"));
    var null_doc = assets::GltfDoc { 0 };
    check("null doc", anim::skeleton_load(null_doc, 0) == 0
        && contains(anim::last_error(), "null glTF"));
    check("null doc clip", anim::clip_load(null_doc, 0, skel) == 0
        && contains(anim::last_error(), "null glTF"));

    assets::gltf_destroy(doc);
    assets::gltf_destroy(doc); // double-destroy: safe no-op

    print("anim ok");
}
