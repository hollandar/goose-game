// M9-T9 demo: the walkable PBR showcase — Intel's 2022 Sponza through
// the full v0.2 stack (R-DEMO-1..9, §12B):
//
//   * the Sponza subset (tools/sponza/subset/, fetched by
//     tools/fetch_sponza.py — R-DEMO-2's build-time fetch; the demo
//     fails with the fetch command named when the subset is absent),
//     mirrored into the scene container exactly like 01_scene (one
//     entity per node + one child entity per primitive — gltf_scene_draws
//     emits one draw per (node, prim), so the bridge pairs them 1:1),
//     saved to a binary scene file and reloaded from it (R-DEMO-8's
//     round trip: build -> save -> load -> render),
//   * the full lighting stack (R-DEMO-4): the recorded light rig below
//     (the glTF's own 24 KHR_lights_punctual lights are zero-intensity
//     placeholders — the demo authors the rig), IBL from the sky
//     fixture's prefiltered cube, the sun's cascaded shadows, ACES
//     tonemapping + FXAA, and exponential distance fog (R-SKY-4 v1),
//   * two quality tiers (R-DEMO-4/R-DEMO-6): --tier=hi (default — the
//     2048^2 texture set, full shadow settings) and --tier=lo (the
//     1024^2 set + reduced shadow settings — the headless-CI tier),
//   * the walkability half (R-DEMO-5): a Jolt character controller over
//     static triangle-mesh colliders built from the base meshes' own
//     triangles (decimated by the collision band), the FP camera riding
//     the character's feet, fly/no-clip on F, and the recorded
//     checkpoint route — R-DEMO-7's probe walks it headless
//     (teleport-based; the PROBE lines are the CI's gate),
//   * the soundscape half (R-DEMO-9, §12A): the §12A integration
//     testbed — the entrance ambient bed, two localized one-shots (the
//     entrance auto-fire + the arcade's E key), the zone reverb drives,
//     the occlusion transition behind the south colonnade (the
//     survey-verified source + acoustic scene), and the listener tied
//     to the camera; the headless CI exercises the whole audio path on
//     the null device (the AUDIO_SUMMARY line).
//
// Scale (R-DEMO-3): 1 glTF unit = 1 meter, Y-up. The measured world
// bounding box of the base scene is 36.25 x 19.89 x 23.77 m (X x Y x Z;
// the first-floor walkable surface sits at Y ~ 0, the columns run
// 3.06 m — the real palace's arcade proportions), recorded in
// examples/07_sponza/README.md; collision (M9-T9's walkability half)
// matches the visual scale 1:1.
//
// The light rig (recorded — R-DEMO-4): one directional sun (warm white,
// shadows on, TOWARD normalize(0.25, 0.8, 0.55) — the same direction
// 01_scene's goldens pin) + seven warm point lights at the glTF's own
// first-floor lamp-node positions, verbatim — 8 lights, exactly the
// shader's budget of 8. Fog: a faint
// blue-grey haze (density 0.006 1/m — transmittance ~0.81 across the
// 36 m courtyard; depth cue without hiding the architecture).
//
// Run from the repo root (the subset must exist — fetch_sponza.py):
//   goose run examples/07_sponza/game.goose                 (windowed walk)
//   goose run examples/07_sponza/game.goose -- --tier=lo   (reduced tier)
//   goose run examples/07_sponza/game.goose -- --frames=30 (cap override)
// Headless: VK_EXT_headless_surface, capped at the frame cap, golden
// screenshot saved (golden.ppm); windowless render failure is FATAL
// (the CI golden gate must not pass on a stale golden.ppm). Headless
// runs also fire the R-DEMO-7 checkpoint probes after the frame loop
// (the PROBE lines — tools/verify_sponza_run.py gates them) and the
// scripted audio drives (the AUDIO_SUMMARY line).
//
// Provenance/license: the subset carries SPONZA-PROVENANCE.md +
// credits_license.txt (CC BY 4.0 + Intel's preface — R-DEMO-1); the
// demo prints the attribution line at startup so every run carries it.
import engine from "../..";
import engine.render;
import engine.assets;
import engine.scene;
import engine.camera;
import engine.sky;
import engine.physics;
import engine.audio;
import os;
import vec;   // length, dot, cross, normalize
import mat;   // mul, inverse
import quat;  // quat_cast, compose, rotation
import math;  // sin / sqrt / PI (the reverb tone + the RMS)

// --- the subset's paths (R-DEMO-2's fetch tree; relative to the repo
// root — the examples' run convention) ----------------------------------------

const GLTF_HI: const u8[:] = "tools/sponza/subset/NewSponza_Main_glTF_003.gltf";
const GLTF_LO: const u8[:] = "tools/sponza/subset/NewSponza_Main_1k.gltf";
const SKY_PATH: const u8[:] = "test/fixtures/sky_equirect.png";
const SCENE_PATH: const u8[:] = "examples/07_sponza/sponza.scene";

// The sky cubemap chain (01_scene's pin): face 64, the full 7-level
// pyramid — the roughness->mip mapping gets every level.
const SKY_FACE:   i32 = 64;
const SKY_LEVELS: i32 = 7;

// --- the recorded light rig (R-DEMO-4) ----------------------------------------

// The sun: TOWARD the light (mesh_pbr's convention), warm white.
const SUN_X: f64 = 0.24937659; // normalize(0.25, 0.8, 0.55)
const SUN_Y: f64 = 0.79800509;
const SUN_Z: f64 = 0.54862577;
const SUN_INT: f64 = 3.0;

// The arcade lamps: the glTF's own KHR_lights_punctual nodes, positions
// VERBATIM (the authored rig — the engine does not parse that extension,
// the glTF's lights are zero-intensity placeholders; R-DEMO-4 records
// this demo-authored re-creation). Seven first-floor lamps: the six
// corridor lamps lining both arcades (x = 10.02 / 6.14 / 2.19 at
// z = -4.8 / +4.7, ~4 m apart — the spacing that lights every column
// bay) plus the entrance lamp. Ordered nearest-spawn-first so a budget
// overrun drops the far end of the corridor, not the opening shot;
// sun + 7 = 8 = the default budget exactly. The 2nd-floor gallery
// lamps stay out (the budget; the gallery reads off the corridor's
// spill). Point lights never cast in v1 (ADR-12 defers omni maps), so
// shadows stay off. The intensity is the arcade's real scale, not
// 02_lit's close-up accent values: mesh_pbr's falloff is 1/d^2 x the
// range window, and the lamps hang ~2.5 m above the eye line with the
// camera 4-12 m away, so 15 would sit ~4x under the IBL ambient
// (Sponza's median stone albedo is 0.18 — the ambient alone reads
// ~0.06-0.09 radiance). 220 gives ~0.4 radiance at 5 m (a readable
// warm pool over the ambient), a hot disc under each lamp, and
// sub-ambient falloff past ~10 m; the 16 m range window keeps the pool
// from clipping at the arcade walls.
const LAMP_X: f64[7] = [10.02, 10.02, 6.14, 6.14, 2.19, 2.19, 15.62];
const LAMP_Y: f64[7] = [4.17, 4.17, 4.17, 4.17, 4.17, 4.17, 3.28];
const LAMP_Z: f64[7] = [-4.79, 4.76, -4.81, 4.74, -4.81, 4.74, -0.92];
const LAMP_INT: f64 = 220.0;
const LAMP_RANGE: f64 = 16.0;

// The fog (R-SKY-4 v1): faint blue-grey, 0.006 1/m.
const FOG_R: f32 = 0.62;
const FOG_G: f32 = 0.66;
const FOG_B: f32 = 0.72;
const FOG_DENSITY: f32 = 0.006;

// --- the camera + spawn (R-DEMO-3's scale: meters, Y-up) -----------------------

// The opening pose: eye height 1.7 m near the entrance end (the glTF's
// entrance lamp sits at x ~ 15.6), looking down -X along the nave
// (yaw pi/2 — the camera's forward is -Z at yaw 0, so pi/2 turns it to
// -X): the floor recedes to the far doors + arches ~10.5 m out, with
// the colonnades framing the corridor (the c3 view fan: nothing nearer
// than ~5 m, so the shot reads deep). The walkability half (M9-T9's
// collision) spawns the same point on the first-floor surface.
// X=11 (not 12): the ray-probed open floor — at x=12 the floor steps
// down 0.22 m (the entrance threshold) and the capsule's 0.4 m radius
// catches the riser (measured: it slid the character 8 cm east into a
// rest 7 cm above the lower floor); x=11 is flat nave floor, the riser
// 0.76 m east of the spawn — the capsule's east edge clears it by
// 0.36 m, and step_up 0.4 m would climb it even on contact (README).
const CAM_X: f64 = 11.0;
const CAM_Y: f64 = 1.7;
const CAM_Z: f64 = 0.0;
const CAM_YAW: f64 = 1.5707963267948966; // pi/2
const CAM_FAR: f64 = 200.0;

// --- the walkability half (R-DEMO-5) ---------------------------------------------

// The collision band: a base-mesh prim joins the static collider set
// when its world AABB overlaps this Y window — everything the walker's
// capsule can touch (floor, columns, walls, doors, railings, the
// first-floor statues). The overhead arches, the gallery slab, the roof
// and the second floor stay out: 89 prims / 592k triangles of the
// base's 405 / 3.75M (measured off the accessors' min/max; recorded in
// examples/07_sponza/README.md). The export carries zero-area slivers
// (Jolt's MeshShape refuses a whole mesh over ONE degenerate triangle),
// so the bake filters them at 100x Jolt's own epsilon — 445,186
// triangles survive the band + the filter.
const COLL_Y0: f64 = -0.5;
const COLL_Y1: f64 = 2.4;

// The character: the capsule 05_game pins — radius 0.4, half-height 0.6
// (a 2.0 m capsule; Jolt's CharacterVirtual, R-PHY-5).
const CHAR_RADIUS: f64 = 0.4;
const CHAR_HALF_H: f64 = 0.6;
// The camera's eye above the feet (the FP config's default is 0 — the
// character IS the feet; 1.7 m matches the opening pose's eye height).
const EYE_OFFSET: f64 = 1.7;

// The spawn: the opening pose's X/Z on the first-floor surface (feet;
// the capsule settles onto Y ~ 0 under gravity on the first step).
const SPAWN_X: f64 = 11.0;
const SPAWN_Z: f64 = 0.0;

// The recorded checkpoint route (R-DEMO-7's probe input — the probe
// block below walks it, headless): spawn -> down the nave to the west
// end -> back east along the south arcade. Feet positions; Y is the
// settled floor (~0) and the probe's tolerance covers settle. The
// south leg is z=-2.0: the c3 route recorded z=-3.5 unprobed, and the
// c4 capsule survey (8 rays at y=1.0, 0.42 m limit — the capsule's
// radius + margin) found the column rows at z ~ ±2.4..3.5 block it
// (7 of 13 sample points within 0.38 m); z=-2.0 is the clear corridor
// between the rows (the diagonal (-12,0) -> (-6,-2) probes clear too;
// all eight CPs: flat floor at Y ~ 0, head clearance — the survey).
const CP_N:   i64    = 8;
const CP_X:   f64[8] = [11.0, 6.0, 0.0, -6.0, -12.0, -6.0, 0.0, 6.0];
const CP_Z:   f64[8] = [0.0, 0.0, 0.0, 0.0, 0.0, -2.0, -2.0, -2.0];

// The checkpoint probes (R-DEMO-7, headless only): TELEPORT-based —
// the conservative choice (a walk would couple the input timing to the
// physics; teleport + fixed-step settle is input-free and deterministic
// by construction, and the recorded route above is the probe's input).
// Each CP: teleport the feet PROBE_DROP above it — the same 0.05 drop
// the spawn uses, so the settle path is the spawn's — then settle over
// PROBE_SETTLE fixed steps on the camera's own movement policy
// (character_move, zero wish — the input-free twin of the frame loop's
// drive). The bands (the demo's per-line ok + the CI's independent
// gate, tools/verify_sponza_run.py — same numbers, its own copy):
// PROBE_TOL of drift on the probed-clear route (the capsule touches
// nothing at a CP; 5 cm is generous against the expected ~0 and tight
// enough to catch a wall hit), the settle's y band (floor ~0; the
// shim's step_up 0.4 would mask a ledge up to 0.4 — the band stops
// well below it), and walkable-ground support.
const PROBE_DROP:   f64 = 0.05;
const PROBE_SETTLE: i64 = 30;
const PROBE_TOL:    f64 = 0.05;
const PROBE_Y_LO:   f64 = -0.10;
const PROBE_Y_HI:   f64 = 0.25;

// The headless sim step (05_game's convention): the character's walk
// integrates on the fixed step so the checkpoint probes are
// deterministic (R-DEMO-7); windowed runs use the frame's dt.
const FIXED_DT: f64 = 1.0 / 60.0;

// The frame cap (01_scene's convention) — overridable with --frames=N:
// the scene is 3.75M triangles (R-DEMO-6's recorded import budget), so
// the headless/CI runs take a smaller cap than the default.
const FRAME_CAP_DEFAULT: u64 = 120;

// --- the soundscape half (R-DEMO-9, §12A) ------------------------------------------

// The clips (the repo's audio fixtures — the demo runs from the repo
// root; the same relative paths 06_audio uses): clip.wav the 2.0 s
// stereo bed, click.wav the 0.25 s mono one-shot.
const CLIP_BED:  const u8[:] = "test/fixtures/audio/clip.wav";
const CLIP_SHOT: const u8[:] = "test/fixtures/audio/click.wav";

// The bed: the entrance hall's ambient — positional + distance-faded
// (the survey: clear of occlusion from the spawn and mid-walk; the 40 m
// window keeps it audible down the whole nave, fading as the walker
// goes deeper).
const BED_POS: vec3<f32> = vec3<f32> { 13.0, 1.8, 0.0 };
const BED_GAIN: f32 = 0.8;
const BED_MAX_DIST: f32 = 40.0;

// The occluded source: deep in the south arcade, BEHIND the colonnade.
// The recorded series (the demo's headless walk, phonon's binary
// raycast — the ground truth the audible path rides): occluded at the
// spawn x=11 (the decal panels interpose), clear x=10..-4 as the
// walker steps past the spawn-side occluder, occluded again x=-5..-12
// where the next bay's column interposes — the walk's transition path.
// (The design survey's Python probes — 8 endpoint rays, 0.42 m clamp —
// put the boundaries a meter off: x=10 occluded, x=-5 clear. Different
// estimator, same story; phonon's samples-along-the-path are what the
// engine actually does.) The columns + decals acoustic scene carries
// the series (columns alone miss the spawn-side occlusion; the full
// geometry is ~33x this set's triangles for the same series).
const COL_POS: vec3<f32> = vec3<f32> { 2.0, 1.5, -3.8 };
const COL_GAIN: f32 = 0.6;
const COL_MAX_DIST: f32 = 20.0;

// The entrance one-shot's site (the auto-fire's locality: clear at the
// spawn, gone by the west end — distance does the work).
const ENT_POS: vec3<f32> = vec3<f32> { 13.5, 1.5, 0.0 };

// R-AUDIO-15's game-side trick's floor: the occluded sources stay
// faint, never silent (no low-pass on the audible path, R-AUDIO-13).
const OCCL_FLOOR: f32 = 0.15;

// The propagation cadence (10 Hz at 60 fps — 06_audio's). The sim's
// window is 1 s at order 1 — the reverb renderer's duration/order MUST
// match (the R-AUDIO-6 contract).
const PROP_EVERY: i64 = 6;

// The headless script's frames (the CI's deterministic drives — the
// windowed E/R keys' scripted twins + the demo's two walks): the
// entrance one-shot fires on its own, the arcade one-shot follows (the
// E key's twin), the three zone drives run one per frame, then the
// scripted occlusion walk steps the sim listener 1 m per frame down the
// nave. The character does NOT move (R-DEMO-7's probe's job — the
// audio CI exercises the propagation path, not physics).
const ENT_FRAME:  i64 = 10;
const COL_FRAME:  i64 = 14;
const ZONE_FRAME: i64 = 24;
const ZONE_N:     i64 = 3;
const WALK_FRAME: i64 = 30;
const WALK_STEPS: i64 = 24;   // x = 11 .. -12, 1 m per step

// The reverb zone sites (the drive's listener positions — the reverb
// surface is CPU-side by design (no sample-push into the device), so a
// "zone" is the drive's listener): the entrance hall, the nave center,
// the west end. The survey: all three sit on the first-floor surface
// with head clearance.
const ZONE_X: f64[3] = [13.0, 0.0, -10.0];
const ZONE_Y: f64    = 1.7;    // the ear height (the survey's head clearance)

// The zone drives' decode orientation: the identity basis
// ([right(3), up(3), ahead(3)] — reverb_decode_ex's contract). The
// windowed R key decodes through the camera's basis instead; the
// scripted drives use this fixed one (determinism — the RMS is
// orientation-invariant to first order).
const ZONE_ORIENT: f32[9] = [1.0, 0.0, 0.0,
                             0.0, 1.0, 0.0,
                             0.0, 0.0, -1.0];

// The soundscape's entity-bound sources (R-DEMO-8's survival contract:
// the registry is keyed on the entity handle, and the scene file
// carries slot + generation as-is, so sources bound BEFORE the round
// trip's save survive it — the handles ride the file). Globals, not a
// tuple return: the frame loop, the fallback rebuild, and the teardown
// all read them (the demo's g_ convention).
var g_ent_bed:      u32 = 0;
var g_ent_col:      u32 = 0;
var g_ent_shot_col: u32 = 0;
var g_ent_shot_ent: u32 = 0;
var g_src_bed:      u64 = 0;
var g_src_col:      u64 = 0;
var g_src_shot_col: u64 = 0;
var g_src_shot_ent: u64 = 0;

/// Bind the four soundscape sources to fresh entities + set their
/// initial states (the bed + the arcade source loop; the two one-shots
/// are transients). Returns the bed's source handle (0 on refusal —
/// the caller FATALs; the audible core is a hard requirement, unlike
/// propagation). Called BEFORE the round trip's save (the entities ride
/// the file); the unwritable-scene fallback rebinds (the fresh
/// entities get fresh handles — the stale registry entries sweep on the
/// rebind's registry_sweep, entity_valid failing after clear()).
/// Example:
///     let src = bind_audio_sources();
fn bind_audio_sources() -> u64 {
    g_ent_bed = scene::entity_new();
    g_ent_col = scene::entity_new();
    g_ent_shot_col = scene::entity_new();
    g_ent_shot_ent = scene::entity_new();
    if g_ent_bed == scene::ENTITY_NONE || g_ent_col == scene::ENTITY_NONE
            || g_ent_shot_col == scene::ENTITY_NONE
            || g_ent_shot_ent == scene::ENTITY_NONE {
        return 0;
    }
    g_src_bed = audio::source_bind(g_ent_bed, 0);
    g_src_col = audio::source_bind(g_ent_col, 0);
    g_src_shot_col = audio::source_bind(g_ent_shot_col, 0);
    g_src_shot_ent = audio::source_bind(g_ent_shot_ent, 0);
    if g_src_bed == 0 || g_src_col == 0 || g_src_shot_col == 0
            || g_src_shot_ent == 0 {
        return 0;
    }
    // The initial states (the per-tick occlusion scaling re-sets the
    // sustained sources; the entrance one-shot's state is static — the
    // survey: it never occludes).
    var st_bed0 = audio::AudioSourceState {
        pos: BED_POS, gain: BED_GAIN, max_distance: BED_MAX_DIST, .. };
    var st_col0 = audio::AudioSourceState {
        pos: COL_POS, gain: COL_GAIN, max_distance: COL_MAX_DIST, .. };
    var st_sent0 = audio::AudioSourceState {
        pos: ENT_POS, gain: 1.0, .. };
    audio::source_set(g_src_bed, st_bed0);
    audio::source_set(g_src_col, st_col0);
    audio::source_set(g_src_shot_col, st_col0);
    audio::source_set(g_src_shot_ent, st_sent0);
    return g_src_bed;
}

// GLFW key codes (the event stream is a passthrough) + actions.
const KEY_W:      i32 = 87;
const KEY_A:      i32 = 65;
const KEY_S:      i32 = 83;
const KEY_D:      i32 = 68;
const KEY_SPACE:  i32 = 32;
const KEY_C:      i32 = 67;
const KEY_LSHIFT: i32 = 340;
const KEY_F:      i32 = 70;   // the fly/no-clip toggle (R-CAM-3)
const KEY_E:      i32 = 69;   // the arcade one-shot (the soundscape half)
const KEY_R:      i32 = 82;   // the reverb drive at the camera (id.)
const KEY_ESCAPE: i32 = 256;
const KEY_MAX:    i32 = 512;
const GLFW_PRESS: i32 = 1;
const MOUSE_LEFT: i32 = 0;

// The glTF walk's depth cap (a cyclic node graph terminates instead of
// blowing the stack — assets' own defensive posture).
const WALK_MAX_DEPTH: i64 = 64;

// MeshRenderer.flags bit0 = cast-shadows (every Sponza mesh casts —
// the architecture IS the shadow story).
const SHADOW_FLAG: i32 = 1;

// The spot shadow atlas (02_lit's pin — the rig has no spots, but the
// pipeline's spot binding needs a valid texture; the pack returns
// inactive slots and the pass draws nothing).
const SPOT_ATLAS: i64 = 512;
const SPOT_TILES: i64 = 2;

// --- helpers --------------------------------------------------------------------

// Column-major mat4 (stdlib layout) -> 16 std140 floats, and back
// (01_scene's pair — the demo's only matrix conversions).
fn mat4_f32(m: vec4<f64>[4]) -> f32[16] {
    return [m[0].x as f32, m[0].y as f32, m[0].z as f32, m[0].w as f32,
            m[1].x as f32, m[1].y as f32, m[1].z as f32, m[1].w as f32,
            m[2].x as f32, m[2].y as f32, m[2].z as f32, m[2].w as f32,
            m[3].x as f32, m[3].y as f32, m[3].z as f32, m[3].w as f32];
}

fn f32x16_to_mat4f32(a: const f32[:]) -> vec4<f32>[4] {
    return [vec4<f32> { a[0], a[1], a[2], a[3] },
            vec4<f32> { a[4], a[5], a[6], a[7] },
            vec4<f32> { a[8], a[9], a[10], a[11] },
            vec4<f32> { a[12], a[13], a[14], a[15] }];
}

// base.gltf's directory + a glTF-internal URI (the image resolution
// rule: relative to the .gltf file — the subset's textures/ and
// textures1k/ URIs resolve through here).
fn join_dir(base: const u8[:], name: const u8[:]) -> u8[>..] {
    var out: u8[>..] = [];
    var i:   i64     = base.len - 1;
    while i >= 0 && base[i] != '/' { i -= 1; }
    var k: i64 = 0;
    while k <= i { out.push(base[k]); k += 1; }
    k = 0;
    while k < name.len { out.push(name[k]); k += 1; }
    return out;
}

// One glTF image's resolved path ("" = embedded/none — no byte-extraction
// API exists for those; the subset's URIs are all external).
struct TexPath {
    path: u8[..256] = "",
}

// --- TRS decomposition (glTF node matrix -> scene Transform) ---------------------

struct Decomposed {
    pos:   vec3<f64>,
    rot:   quat<f64>,
    scale: vec3<f64>,
}

// glm's decompose (01_scene's): column norms are the scales, the
// normalised columns are the rotation (quat_cast), the translation rides
// along. A negative determinant (a mirrored node) folds the sign into
// scale.x, glm's convention.
fn decompose_trs(t: const f32[:]) -> Decomposed {
    let c0 = vec3<f64> { t[0], t[1], t[2] };
    let c1 = vec3<f64> { t[4], t[5], t[6] };
    let c2 = vec3<f64> { t[8], t[9], t[10] };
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
    let rot = quat_cast([vec4<f64> { r0.x, r0.y, r0.z, 0.0 },
                         vec4<f64> { r1.x, r1.y, r1.z, 0.0 },
                         vec4<f64> { r2.x, r2.y, r2.z, 0.0 },
                         vec4<f64> { t[12], t[13], t[14], 1.0 }]);
    return Decomposed {
        pos:   vec3<f64> { t[12], t[13], t[14] },
        rot:   rot,
        scale: vec3<f64> { sx * flip, sy, sz },
    };
}

// The recompose deviation of the last decomposed node (the build's
// self-check: compose(decompose(m)) must reproduce m — f32 storage
// rounds at ~1e-6; anything larger means the decomposition is wrong).
var g_trs_dev: f64 = 0.0;

fn trs_check(d: Decomposed, t: const f32[:]) {
    let re = compose(d.pos, d.rot, d.scale);
    var k: i64 = 0;
    while k < 4 {
        var dd = re[k].x - t[k * 4];
        if dd < 0.0 { dd = -dd; }
        if dd > g_trs_dev { g_trs_dev = dd; }
        dd = re[k].y - t[k * 4 + 1];
        if dd < 0.0 { dd = -dd; }
        if dd > g_trs_dev { g_trs_dev = dd; }
        dd = re[k].z - t[k * 4 + 2];
        if dd < 0.0 { dd = -dd; }
        if dd > g_trs_dev { g_trs_dev = dd; }
        k += 1;
    }
}

// One node's local TRS -> a scene Transform (decompose + recompose
// self-check).
fn node_state(doc: assets::GltfDoc, node: i32, parent_e: u32)
        -> scene::Transform, bool {
    var st = scene::Transform { .. };
    let t = assets::gltf_node_transform(doc, node);
    if t.len != 16 { return st, false; }
    let dec = decompose_trs(t);
    trs_check(dec, t);
    st.pos = dec.pos;
    st.rot = dec.rot;
    st.scale = dec.scale;
    st.parent = parent_e;
    return st, true;
}

// One node -> one hierarchy entity (the node's own TRS) + one child
// entity per primitive of its mesh. gltf_scene_draws emits one draw per
// (node, prim) in pre-order DFS, so the bridge pairs the mesh-renderer
// entities (filtered in slot order) 1:1 with the draws: the primitive
// children carry identity transforms under the node entity, and
// world_update composes the same parent*local chain the draws'
// transforms accumulate. Returns the primitive-entity count under this
// node, -1 on any failure.
recursive fn build_node(doc: assets::GltfDoc, node: i32, parent_e: u32,
                        gltf_asset: u32, depth: i64) -> i32 {
    if depth > WALK_MAX_DEPTH { return -1; }
    let e = scene::entity_new();
    if e == scene::ENTITY_NONE { return -1; }
    let st, ok = node_state(doc, node, parent_e);
    if !ok { return -1; }
    if scene::transform_set(e, st) != 0 { return -1; }
    var n: i32 = 0;
    let nm = assets::gltf_node_mesh(doc, node);
    if nm >= 0 {
        // One child entity per primitive (mesh = the glTF's asset-table
        // index; material 0 = "the primitive's own glTF material" — the
        // bridge convention 01_scene documents).
        let np = assets::gltf_prim_count(doc, nm);
        var p: i32 = 0;
        while p < np {
            let pe = scene::entity_new();
            if pe == scene::ENTITY_NONE { return -1; }
            let pt = scene::Transform { .. };
            pt.parent = e;
            if scene::transform_set(pe, pt) != 0 { return -1; }
            let mr = scene::MeshRenderer { mesh: gltf_asset, material: 0,
                                           flags: SHADOW_FLAG };
            if scene::mesh_renderer_set(pe, mr) != 0 { return -1; }
            n += 1;
            p += 1;
        }
    }
    let nc = assets::gltf_node_child_count(doc, node);
    var c: i32 = 0;
    while c < nc {
        let r = build_node(doc, assets::gltf_node_child(doc, node, c), e,
                           gltf_asset, depth + 1);
        if r < 0 { return -1; }
        n += r;
        c += 1;
    }
    return n;
}

// The collider bake's node stack entry (the iterative walk, ADR-04 —
// assets' WalkEntry shape, plus the depth cap's counter).
struct CollEntry {
    node:  i32,
    depth: i64,
    world: vec4<f32>[4],
}

/// A point through a column-major float4x4 (the stdlib mat layout:
/// m[3] is the translation column; the product is x*col0 + y*col1 +
/// z*col2 + col3).
fn xform(m: vec4<f32>[4], p: vec3<f64>) -> vec3<f64> {
    return vec3<f64> {
        m[0].x * p.x + m[1].x * p.y + m[2].x * p.z + m[3].x,
        m[0].y * p.x + m[1].y * p.y + m[2].y * p.z + m[3].y,
        m[0].z * p.x + m[1].z * p.y + m[2].z * p.z + m[3].z,
    };
}

/// The static collider set (R-DEMO-5): one static triangle-mesh body
/// over every base-mesh prim whose world AABB overlaps the collision
/// band — the collider set IS the base meshes' own triangles, decimated
/// by reach (the band), not by hand. The instance transform is baked
/// into the vertices (the body's position is translation-only), world
/// space, into one growable buffer pair; the walk is order-independent
/// (one body, one BVH), so it re-walks the glTF node chain itself
/// instead of pairing against the render draws.
/// Example:
///     var world = physics::world_create();
///     let doc = assets::gltf_load(path);
///     let coll = build_colliders(world, doc);
fn build_colliders(world: u64, doc: assets::GltfDoc) -> u64 {
    var verts: f32[>..] = [];
    var tris:  u32[>..] = [];
    var stack: CollEntry[>..] = [];
    var kept:  i64 = 0;
    var degen: i64 = 0;
    var r = assets::gltf_scene_root_count(doc, 0) - 1;
    while r >= 0 {
        let root = assets::gltf_scene_root(doc, 0, r);
        stack.push(CollEntry { node: root, depth: 0,
                               world: assets::mat4_of(
                                   assets::gltf_node_transform(doc, root)) });
        r -= 1;
    }
    while stack.len > 0 {
        let e = stack.pop();   // growable pop = last in, first out
        let nm = assets::gltf_node_mesh(doc, e.node);
        if nm >= 0 {
            var p: i32 = 0;
            while p < assets::gltf_prim_count(doc, nm) {
                // POSITION by semantic, not by slot order (the attr
                // array's order is the glTF file's, not a contract).
                let pa = assets::gltf_prim_attr_find(doc, nm, p,
                                                     assets::ATTR_POSITION);
                if pa < 0 { p += 1; continue; }
                let lv = assets::gltf_prim_attr_data(doc, nm, p, pa);
                let li = assets::gltf_prim_indices(doc, nm, p);
                let nv = lv.len / 3;
                if nv > 0 && li.len >= 3 {
                    // Transform once; the band test rides the same pass.
                    var tv: f32[>..] = [];
                    tv.resize(nv * 3, 0.0);
                    var ymin: f64 =  1e30;
                    var ymax: f64 = -1e30;
                    var v: i64 = 0;
                    while v < nv {
                        let wp = xform(e.world, vec3<f64> {
                            lv[3 * v], lv[3 * v + 1], lv[3 * v + 2] });
                        tv[3 * v]     = wp.x as f32;
                        tv[3 * v + 1] = wp.y as f32;
                        tv[3 * v + 2] = wp.z as f32;
                        if wp.y < ymin { ymin = wp.y; }
                        if wp.y > ymax { ymax = wp.y; }
                        v += 1;
                    }
                    if ymax > COLL_Y0 && ymin < COLL_Y1 {
                        let off = (verts.len / 3) as u32;
                        var k: i64 = 0;
                        while k < tv.len { verts.push(tv[k]); k += 1; }
                        var t: i64 = 0;
                        while t + 2 < li.len {
                            // Jolt's MeshShape refuses the WHOLE mesh on
                            // one degenerate triangle (cross^2 < 1e-12 in
                            // its f32 math — exported meshes carry
                            // zero-area slivers). Filter at 100x that
                            // margin in f64: strictly stricter, so nothing
                            // Jolt would reject survives; the micro-slivers
                            // the margin costs are invisible to a walker.
                            let i0 = 3 * (li[t] as i64);
                            let i1 = 3 * (li[t + 1] as i64);
                            let i2 = 3 * (li[t + 2] as i64);
                            let e1x = tv[i1] - tv[i0];
                            let e1y = tv[i1 + 1] - tv[i0 + 1];
                            let e1z = tv[i1 + 2] - tv[i0 + 2];
                            let e2x = tv[i2] - tv[i0];
                            let e2y = tv[i2 + 1] - tv[i0 + 1];
                            let e2z = tv[i2 + 2] - tv[i0 + 2];
                            let cx = e1y * e2z - e1z * e2y;
                            let cy = e1z * e2x - e1x * e2z;
                            let cz = e1x * e2y - e1y * e2x;
                            if cx * cx + cy * cy + cz * cz < 1e-8 {
                                degen += 1;
                                t += 3;
                                continue;
                            }
                            tris.push(li[t] + off);
                            tris.push(li[t + 1] + off);
                            tris.push(li[t + 2] + off);
                            t += 3;
                        }
                        kept += 1;
                    }
                }
                p += 1;
            }
        }
        // Children, reversed: the LIFO stack yields pre-order DFS in
        // glTF child order (assets' walk's shape; the depth cap keeps a
        // cyclic node graph from spinning forever).
        if e.depth < WALK_MAX_DEPTH {
            var c = assets::gltf_node_child_count(doc, e.node) - 1;
            while c >= 0 {
                let child = assets::gltf_node_child(doc, e.node, c);
                stack.push(CollEntry {
                    node:  child,
                    depth: e.depth + 1,
                    world: mul(e.world, assets::mat4_of(
                                assets::gltf_node_transform(doc, child))),
                });
                c -= 1;
            }
        }
    }
    print("collider bake: ", kept, " prims · ", tris.len / 3,
          " triangles · ", verts.len / 3, " verts (band Y[", COLL_Y0,
          ", ", COLL_Y1, "; ", degen, " degenerate filtered)");
    let pos: f32[3] = [0.0, 0.0, 0.0];
    return physics::body_create_trimesh(world, verts, tris, pos,
                                        scene::MOTION_STATIC as u32);
}

// The acoustic scene's prim filter (R-DEMO-9): the colonnade + the
// first-floor decal panels — the survey (README) shows THIS set
// reproducing the recorded occlusion series exactly (the spawn-side
// occlusion rides the decal panels; the west-end re-occlusion rides
// the x ~ 0.15 column). "columns_1stfloor_01".."_05" by prefix;
// "decals_1st_floor" exact (the 2nd/3rd-floor decals stay out).
fn name_is_acoustic(nm: const u8[:]) -> bool {
    // "columns_1stfloor" is 16 chars: the prefix branch takes len >= 16
    // (the real nodes carry the _01.._05 suffix); the decals branch is
    // the exact 16-char match.
    if nm.len >= 16 {
        var ok = true;
        var k: i64 = 0;
        while k < 16 {
            if nm[k] != "columns_1stfloor"[k] { ok = false; }
            k += 1;
        }
        if ok { return true; }
    }
    if nm.len == 16 {
        var ok = true;
        var k: i64 = 0;
        while k < 16 {
            if nm[k] != "decals_1st_floor"[k] { ok = false; }
            k += 1;
        }
        return ok;
    }
    return false;
}

/// The acoustic scene (R-DEMO-9): the colonnade + decal panels' OWN
/// world-baked triangles — the same degenerate filter as the collider
/// bake (100x Jolt's epsilon — phonon's ray tracer gets the same clean
/// input), one stone material (low absorption — the arcade's stone
/// reads reflective in the IRs), no band test (the reflections ride
/// the columns' full height). The bake re-walks the glTF node chain
/// independently — the same posture as build_colliders vs the render
/// draws (order-independent, one scene). Returns the scene handle
/// (0 on refusal — the caller degrades to the audible core alone,
/// R-AUDIO-13).
/// Example:
///     let doc = assets::registry_gltf(path);
///     var ascene = build_acoustic(pctx, doc);
fn build_acoustic(pctx: u64, doc: assets::GltfDoc) -> u64 {
    var ascene = audio::scene_create(pctx);
    if ascene == 0 {
        print("WARN: acoustic scene_create failed");
        return 0;
    }
    var verts: f32[>..] = [];
    var tris:  i32[>..] = [];
    var stack: CollEntry[>..] = [];
    var kept:  i64 = 0;
    var degen: i64 = 0;
    var r = assets::gltf_scene_root_count(doc, 0) - 1;
    while r >= 0 {
        let root = assets::gltf_scene_root(doc, 0, r);
        stack.push(CollEntry { node: root, depth: 0,
                               world: assets::mat4_of(
                                   assets::gltf_node_transform(doc, root)) });
        r -= 1;
    }
    while stack.len > 0 {
        let e = stack.pop();   // growable pop = last in, first out
        // The name gate rides the node, BEFORE the prim transforms —
        // only the matched meshes pay for the bake.
        if name_is_acoustic(assets::gltf_node_name(doc, e.node)) {
            let nm = assets::gltf_node_mesh(doc, e.node);
            if nm >= 0 {
                var p: i32 = 0;
                while p < assets::gltf_prim_count(doc, nm) {
                    // POSITION by semantic, not by slot order (the
                    // collider bake's convention).
                    let pa = assets::gltf_prim_attr_find(doc, nm, p,
                                                         assets::ATTR_POSITION);
                    if pa < 0 { p += 1; continue; }
                    let lv = assets::gltf_prim_attr_data(doc, nm, p, pa);
                    let li = assets::gltf_prim_indices(doc, nm, p);
                    let nv = lv.len / 3;
                    if nv > 0 && li.len >= 3 {
                        var tv: f32[>..] = [];
                        tv.resize(nv * 3, 0.0);
                        var v: i64 = 0;
                        while v < nv {
                            let wp = xform(e.world, vec3<f64> {
                                lv[3 * v], lv[3 * v + 1], lv[3 * v + 2] });
                            tv[3 * v]     = wp.x as f32;
                            tv[3 * v + 1] = wp.y as f32;
                            tv[3 * v + 2] = wp.z as f32;
                            v += 1;
                        }
                        let off = (verts.len / 3) as u32;
                        var k: i64 = 0;
                        while k < tv.len { verts.push(tv[k]); k += 1; }
                        var t: i64 = 0;
                        while t + 2 < li.len {
                            // The collider bake's filter, verbatim (the
                            // same epsilon, the same margin — one input
                            // quality for both consumers).
                            let i0 = 3 * (li[t] as i64);
                            let i1 = 3 * (li[t + 1] as i64);
                            let i2 = 3 * (li[t + 2] as i64);
                            let e1x = tv[i1] - tv[i0];
                            let e1y = tv[i1 + 1] - tv[i0 + 1];
                            let e1z = tv[i1 + 2] - tv[i0 + 2];
                            let e2x = tv[i2] - tv[i0];
                            let e2y = tv[i2 + 1] - tv[i0 + 1];
                            let e2z = tv[i2 + 2] - tv[i0 + 2];
                            let cx = e1y * e2z - e1z * e2y;
                            let cy = e1z * e2x - e1x * e2z;
                            let cz = e1x * e2y - e1y * e2x;
                            if cx * cx + cy * cy + cz * cz < 1e-8 {
                                degen += 1;
                                t += 3;
                                continue;
                            }
                            tris.push((li[t] + off) as i32);
                            tris.push((li[t + 1] + off) as i32);
                            tris.push((li[t + 2] + off) as i32);
                            t += 3;
                        }
                        kept += 1;
                    }
                    p += 1;
                }
            }
        }
        // Children, reversed: the LIFO stack yields pre-order DFS in
        // glTF child order (the collider bake's walk, same shape).
        if e.depth < WALK_MAX_DEPTH {
            var c = assets::gltf_node_child_count(doc, e.node) - 1;
            while c >= 0 {
                let child = assets::gltf_node_child(doc, e.node, c);
                stack.push(CollEntry {
                    node:  child,
                    depth: e.depth + 1,
                    world: mul(e.world, assets::mat4_of(
                                assets::gltf_node_transform(doc, child))),
                });
                c -= 1;
            }
        }
    }
    if tris.len == 0 {
        print("WARN: acoustic bake empty — no propagation");
        audio::scene_destroy(ascene);
        return 0;
    }
    let stone = audio::material_data(audio::Material {
        absorption:   vec3<f32> { 0.15, 0.12, 0.10 },
        scattering:   0.6,
        transmission: vec3<f32> { 0.03, 0.03, 0.03 } });
    var ids: i32[>..] = [];
    ids.resize(tris.len / 3, 0);   // ONE material index per triangle
    if audio::mesh_add(ascene, verts, tris, stone, ids) == 0 {
        print("WARN: acoustic mesh_add failed — no propagation");
        audio::scene_destroy(ascene);
        return 0;
    }
    audio::scene_commit(ascene);
    print("acoustic scene: ", kept, " prims · ", tris.len / 3,
          " triangles · ", verts.len / 3, " verts (columns + decals; ",
          degen, " degenerate filtered)");
    return ascene;
}

/// The camera's Listener in the sim's f32 space (06_audio's pair —
/// right = normalize(cross(fw, (0,1,0))), up = cross(right, fw); the
/// velocity is NOT carried here — the device listener keeps it through
/// listener_bind_camera).
/// Example:
///     audio::set_listener(sim, sim_listener_of(cam));
fn sim_listener_of(cam: camera::Camera) -> audio::Listener {
    let fw = camera::forward(cam);
    var rx = -fw.z;
    var rz = fw.x;
    let rl = sqrt(rx * rx + rz * rz);
    if rl < 1e-9 { rx = 1.0; rz = 0.0; } else { rx = rx / rl; rz = rz / rl; }
    let ux = -rz * fw.y;
    let uy = rz * fw.x - rx * fw.z;
    let uz = rx * fw.y;
    return audio::Listener {
        right: vec3<f32> { rx as f32, 0.0, rz as f32 },
        up:    vec3<f32> { ux as f32, uy as f32, uz as f32 },
        ahead: vec3<f32> { fw.x as f32, fw.y as f32, fw.z as f32 },
        pos:   audio::to_sim(cam.pos),
    };
}

/// The camera's basis as the 9-float decode orientation
/// ([right(3), up(3), ahead(3)] — reverb_decode_ex's contract; the
/// windowed R key's decode). The scripted zone drives use ZONE_ORIENT.
/// Example:
///     let o = listener_orient_of(cam);
fn listener_orient_of(cam: camera::Camera) -> f32[9] {
    let l = sim_listener_of(cam);
    return [l.right.x, l.right.y, l.right.z,
            l.up.x, l.up.y, l.up.z,
            l.ahead.x, l.ahead.y, l.ahead.z];
}

/// One reverb drive (the R key + the headless zone drives' shared
/// body — 06_audio's shape): a reflections run (one consumable IR
/// generation), the deterministic 440 Hz decaying tone (linear
/// envelope — no library variance) through reverb_render, the
/// Ambisonics decoded to stereo through `orient` (the
/// [right(3), up(3), ahead(3)] basis — reverb_decode_ex's contract).
/// Returns the decoded stereo's RMS (-1 on a refusal).
/// Example:
///     let rms = reverb_drive(rev, sim, ssrc_col, orient, f);
fn reverb_drive(rev: u64, sim: u64, src: u64, orient: const f32[:],
                f: i64) -> f32 {
    audio::sim_run_reflections(sim);
    // The tone: 440 Hz, linear decay over the block.
    var tone: f32[1024] = [0.0; 1024];
    var i: i64 = 0;
    while i < 1024 {
        let t = i / 48000.0;
        tone[i] = (sin(2.0 * PI * 440.0 * t) * (1.0 - i / 1024.0)) as f32;
        i += 1;
    }
    // Order 1 -> (1+1)^2 = 4 Ambisonics planes of 1024.
    var amb: f32[4096] = [0.0; 4096];
    let st = audio::reverb_render(rev, sim, src, tone, amb);
    var out: f32[2048] = [0.0; 2048];
    let st2 = audio::reverb_decode_ex(rev, amb, out, orient);
    if st != audio::Status.Ok || st2 != audio::Status.Ok {
        print("reverb: frame=", f, " render=",
              if st == audio::Status.Ok { "ok" } else { "err" },
              " decode=", if st2 == audio::Status.Ok { "ok" } else { "err" });
        return -1.0;
    }
    var acc: f64 = 0.0;
    var j: i64 = 0;
    while j < 2048 {
        acc += out[j] * out[j];
        j += 1;
    }
    return sqrt(acc / 2048.0) as f32;
}

/// The zone drive's label (the print + the summary's field).
fn zone_name(zi: i64) -> const u8[:] {
    if zi == 0 { return "entrance"; }
    if zi == 1 { return "nave"; }
    return "west";
}

// A draw's material is a glTF alphaMode BLEND one (the dirt decals).
fn is_blended(blends: const bool[:], m: i32) -> bool {
    return m >= 0 && m < blends.len as i32 && blends[m];
}

// The light rig (R-DEMO-4's recorded rig): the sun entity + the seven
// arcade lamps, as scene Light entities (the light list's source —
// light_list_build culls + orders them; the directional first).
fn build_lights() {
    let sun_e = scene::entity_new();
    if sun_e == scene::ENTITY_NONE {
        print("FATAL: sun entity_new failed");
        return;
    }
    var t_sun = scene::Transform { .. };
    t_sun.rot = rotation(vec3<f64> { 0.0, 0.0, 1.0 },
                         normalize(vec3<f64> { SUN_X, SUN_Y, SUN_Z }));
    scene::transform_set(sun_e, t_sun);
    let lt_sun = scene::Light { .. };
    scene::name_set(sun_e, "sun");
    var lsun = lt_sun;
    lsun.kind = scene::LIGHT_DIRECTIONAL;
    lsun.color = vec3<f64> { 1.0, 0.95, 0.85 };
    lsun.intensity = SUN_INT;
    lsun.shadows = true;
    scene::light_set(sun_e, lsun);
    var i: i64 = 0;
    while i < 7 {
        let le = scene::entity_new();
        if le == scene::ENTITY_NONE {
            print("WARN: lamp entity ", i, " refused");
            i += 1;
            continue;
        }
        var t = scene::Transform { .. };
        t.pos = vec3<f64> { LAMP_X[i as i64], LAMP_Y[i as i64],
                            LAMP_Z[i as i64] };
        scene::transform_set(le, t);
        var lt = scene::Light { .. };
        lt.kind = scene::LIGHT_POINT;
        lt.color = vec3<f64> { 1.0, 0.62, 0.3 };
        lt.intensity = LAMP_INT;
        lt.range = LAMP_RANGE;
        scene::light_set(le, lt);
        i += 1;
    }
}

// The SHADOWS variant's 228-float frame block (02_lit's layout):
// view@0, proj@16, light_dir@32 (the sun — unused by the PBR_LIGHTS
// variants but kept consistent), light_color@36, cam_pos@40,
// fog@44 (R-SKY-4 v1), the cascade vps@48 + params@112 + splits@128
// from cv, the spot slots@132 (96 floats).
fn frame228_build(vf: const f32[:], pf: const f32[:],
                  cam: vec3<f32>, cv: scene::CascadeView,
                  slots: const f32[:]) -> f32[228] {
    var f: f32[228] = [0.0; 228];
    var k: i64      = 0;
    while k < 16 { f[k] = vf[k]; f[k + 16] = pf[k]; k += 1; }
    f[32] = SUN_X as f32;
    f[33] = SUN_Y as f32;
    f[34] = SUN_Z as f32;
    f[36] = 1.0;
    f[37] = 0.95;
    f[38] = 0.85;
    f[40] = cam.x;
    f[41] = cam.y;
    f[42] = cam.z;
    let fp = sky::pack_fog(sky::fog());
    let fi = sky::fog_frame_index();
    f[fi] = fp[0];
    f[fi + 1] = fp[1];
    f[fi + 2] = fp[2];
    f[fi + 3] = fp[3];
    var c: i64 = 0;
    while c < cv.count {
        var r: i64 = 0;
        while r < 4 {
            let col4 = cv.vps[c * 4 + r];
            let o = 48 + c * 16 + r * 4;
            f[o] = col4.x as f32;
            f[o + 1] = col4.y as f32;
            f[o + 2] = col4.z as f32;
            f[o + 3] = col4.w as f32;
            r += 1;
        }
        f[112 + c * 4 + 0] = cv.params[c * 4 + 0];
        f[112 + c * 4 + 1] = cv.params[c * 4 + 1];
        f[112 + c * 4 + 2] = cv.params[c * 4 + 2];
        f[112 + c * 4 + 3] = cv.params[c * 4 + 3];
        c += 1;
    }
    f[128] = cv.splits[0];
    f[129] = cv.splits[1];
    f[130] = cv.splits[2];
    f[131] = cv.splits[3];
    k = 0;
    while k < 96 { f[132 + k] = slots[k]; k += 1; }
    return f;
}

fn main() {
    var v: u8[>..] = [];
    engine::version(v);
    print("engine ", v, " · M9 demo: Sponza (Intel 2022, CC BY 4.0 —",
          " Frank Meinl; see tools/sponza/subset/SPONZA-PROVENANCE.md)");

    // --- CLI: the tier + the frame-cap override (R-DEMO-4/6) -------------------
    // The demo's own args (the engine's config layer ignores unknown
    // keys): --tier=hi|lo (the texture tier + the reduced shadow
    // settings as a bundle) and --frames=N (the cap override — the
    // headless/CI runs take a smaller cap than the 3.75M-tri scene's
    // default).
    var cli: (const u8[:])[>..] = [];
    for a in args() { cli.push(a); }
    var tier_lo = false;
    var frame_cap = FRAME_CAP_DEFAULT;
    var ca: i64 = 0;
    while ca < cli.len {
        let a = cli[ca];
        var k: i64 = 0;
        while k < a.len {
            if a[k] == '-' || a[k] == '=' { k += 1; } else { break; }
        }
        let body = a[k..];
        if body.len >= 7 {
            var same = true;
            var j: i64 = 0;
            while j < 4 { if body[j] != "tier"[j] { same = false; } j += 1; }
            if same && body.len >= 7 && body[4] == '='
                    && body[5] == 'l' && body[6] == 'o' {
                tier_lo = true;
            }
        }
        if body.len >= 6 {
            var same = true;
            var j: i64 = 0;
            while j < 6 { if body[j] != "frames"[j] { same = false; } j += 1; }
            if same && body.len >= 7 && body[6] == '=' {
                var n: u64 = 0;
                var j: i64 = 7;
                while j < body.len {
                    n = n * 10 + (body[j] - '0');
                    j += 1;
                }
                if n > 0 { frame_cap = n; }
                // (u8 -> u64 is implicit; no cast — the lint gate)
            }
        }
        ca += 1;
    }
    print("tier: ", if tier_lo { 1 } else { 0 }, " · frame cap ", frame_cap);

    // --- config: defaults -> level file -> CLI (M0-T10's layering) ------------
    var cfg = engine::default_config();
    engine::load_config_file(cfg, "examples/07_sponza/config.json");
    engine::config_apply_args(cfg, cli[..]);

    // The render settings: the same config.json's "render" section +
    // the same CLI argv (02_lit's pattern). The tier overrides the
    // shadow settings AFTER the config layers (the reduced tier is a
    // bundle — R-DEMO-6's headless-CI configuration).
    var s = render::default_settings();
    let cfg_ok = render::settings_load_file(s, "examples/07_sponza/config.json");
    let n_args = render::settings_apply_args(s, cli[..]);
    if tier_lo {
        s.shadow_map_size = 512;
        s.shadow_cascades = 2;
        s.light_budget = 4;
    }
    if !cfg_ok { print("WARN: config.json render section unreadable — defaults"); }
    var map_size = s.shadow_map_size;   // one cascade tile's edge (px)
    var cascades = s.shadow_cascades;   // 1..4
    var atlas: i64 = 2 * map_size;      // the 2x2 cascade atlas
    var mode = render::DRAW_SOLID;
    if s.wireframe { mode = render::DRAW_WIREFRAME; }
    if s.bounds { mode = render::DRAW_BOUNDS; }
    let const_bias = s.shadow_const_bias;
    let slope_scale = s.shadow_slope_scale;
    print("settings: map ", map_size, " cascades ", cascades,
          " bias ", const_bias, "/", slope_scale,
          " budget ", s.light_budget,
          " fxaa ", if s.fxaa { 1.0 } else { 0.0 },
          " thr ", s.fxaa_threshold,
          " mode ", mode, " (", n_args, " CLI overrides)");

    // --- init: window (or headless fallback) + device + swapchain --------------
    guard engine::init(cfg) else { print("engine init failed"); return; }

    // The tier's glTF (declared AFTER init — §5.1: a slice in scope
    // across the init call may alias the device arena; a FIXED buffer
    // here also satisfies §5.2's registry-shrink rule, the way 01_scene's
    // TexPath does).
    var gltf_path: u8[..256] = "";
    if tier_lo { gltf_path = GLTF_LO; } else { gltf_path = GLTF_HI; }
    var sc = engine::swapchain();
    var d = engine::device();
    var w = engine::window();

    // The validation baseline (02_lit's pattern): the loader forwards
    // ICD init failures as ERROR-severity debug messages during physical
    // device enumeration, so the count is already nonzero by the time
    // init returns. The render gate below is the DELTA over setup + the
    // loop.
    var verr0: i64 = 0;
    if cfg.validation && d.handle != 0 {
        verr0 = render::validation_errors(d);
    }

    // --- the subset: the registry loads the glTF + its 72 textures --------
    // (R-DEMO-2's fetch tree; the failure names the fetch command — the
    // subset is the one thing this demo cannot run without.)
    var gltf_ok = assets::registry_load(gltf_path);
    var doc = default<assets::GltfDoc>();
    if gltf_ok { doc = assets::registry_gltf(gltf_path); }
    if doc.handle == 0 {
        print("FATAL: Sponza glTF failed to load: ", gltf_path);
        print("       run: python3 tools/fetch_sponza.py --author",
              "  (or --from-asset once the release asset is published)");
        engine::shutdown();
        exit(1);
    }
    // The glTF's external images, resolved relative to the .gltf (the
    // subset's textures/ or textures1k/ — the tier's own directory).
    var tex_paths: TexPath[>..] = [];
    var ii:        i32          = 0;
    while ii < assets::gltf_image_count(doc) {
        var p: u8[>..] = [];
        let uri = assets::gltf_image_uri(doc, ii);
        if uri.len > 0 { p = join_dir(gltf_path, uri); }
        tex_paths.push(TexPath { path: p });
        if p.len > 0 { assets::registry_load(p); }
        ii += 1;
    }
    // The sRGB role per image: base-color slots upload sRGB (the decode
    // happens in the sampler — mesh_pbr's contract), the data maps
    // (metal-rough/normal/occlusion/emissive) stay linear. An image
    // serving BOTH roles cannot be uploaded one way — fail loudly
    // rather than guess. (Sponza's 72 images each serve exactly one
    // role — verified against the glTF; this is the defensive gate.)
    var img_n = assets::gltf_image_count(doc);
    var is_base: bool[>..] = [];
    is_base.resize(img_n as i64, false);
    var mat_n = assets::gltf_material_count(doc);
    ii = 0;
    while ii < mat_n {
        let m, ok = assets::gltf_material(doc, ii);
        if ok && m.tex.base_color >= 0 {
            is_base[m.tex.base_color] = true;
        }
        ii += 1;
    }
    ii = 0;
    while ii < mat_n {
        let m, ok = assets::gltf_material(doc, ii);
        if ok {
            var slot_i: i64 = 0;
            while slot_i < 4 {
                var pick: i64 = -1;
                if slot_i == 0 { pick = m.tex.metal_rough; }
                if slot_i == 1 { pick = m.tex.normal; }
                if slot_i == 2 { pick = m.tex.occlusion; }
                if slot_i == 3 { pick = m.tex.emissive; }
                if pick >= 0 && pick < is_base.len && is_base[pick] {
                    print("FATAL: image ", pick,
                          " serves both base-color and a data role —",
                          " the sRGB upload cannot serve both");
                    engine::shutdown();
                    exit(1);
                }
                slot_i += 1;
            }
        }
        ii += 1;
    }
    var sky_ok = assets::registry_load(SKY_PATH);
    if !sky_ok { print("WARN: sky fixture unreadable — sky falls back"); }

    // --- build the scene: the glTF bridge + the light rig ----------------------
    // (The container's write side — 01_scene's pattern: asset table,
    // environment, the node walk, then the demo's own lights. The save
    // below round-trips ALL of it (R-DEMO-8).)
    scene::clear();
    var i_gltf = scene::asset_add(gltf_path, assets::registry_hash(gltf_path));
    var i_sky: u32 = 0;
    if sky_ok { i_sky = scene::asset_add(SKY_PATH, assets::registry_hash(SKY_PATH)); }
    ii = 0;
    while ii < tex_paths.len as i32 {
        if tex_paths[ii].path.len > 0 {
            scene::asset_add(tex_paths[ii].path,
                             assets::registry_hash(tex_paths[ii].path));
        }
        ii += 1;
    }
    if i_gltf == 0 {
        print("FATAL: asset table rejected the Sponza glTF");
        engine::shutdown();
        exit(1);
    }
    let senv = scene::Environment {
        tex:     i_sky, yaw: 0.0, pitch: 0.0, roll: 0.0, intensity: 1.0,
        cubemap: false,
    };
    if scene::environment_set(senv) != 0 {
        print("FATAL: scene environment_set failed");
        engine::shutdown();
        exit(1);
    }
    var roots = assets::gltf_scene_root_count(doc, 0);
    var built: i32 = 0;
    var r:     i32 = 0;
    while r < roots {
        let n = build_node(doc, assets::gltf_scene_root(doc, 0, r),
                           scene::ENTITY_NONE, i_gltf, 0);
        if n < 0 { built = -1; break; }
        built += n;
        r += 1;
    }
    if built < 0 {
        print("FATAL: scene build failed (walk cap or entity refusal)");
        engine::shutdown();
        exit(1);
    }
    build_lights();
    print("scene built: ", scene::entity_count(), " entities · ", built,
          " primitive draws · trs deviation ", g_trs_dev);

    // The soundscape's sources: bound BEFORE the round trip's save, so
    // R-DEMO-8's "audio sources placed in the demo survive the round
    // trip" is genuinely exercised — the entities ride the file (slot +
    // generation restored as-is), and the registry's entity keys stay
    // valid across the reload.
    let src_bed0 = bind_audio_sources();
    if src_bed0 == 0 {
        print("FATAL: audio source bind failed (entity or 32-pool)");
        engine::shutdown();
        exit(1);
    }

    // --- save -> reload: the R-DEMO-8 round trip -------------------------------
    // (01_scene's lifecycle: the file is the source of truth; the render
    // runs off the LOADED scene. The save is deterministic — the file
    // regenerates byte-identically.)
    var saved = scene::save();
    if !write_file(SCENE_PATH, saved) {
        print("WARN: scene file unwritable (", SCENE_PATH,
              ") — rendering the in-memory scene");
    }
    scene::clear();
    var rbuf:   u8[>..] = [];
    var loaded: i32     = -1;
    if read_file(SCENE_PATH, rbuf) {
        loaded = scene::load(rbuf);
        if loaded != 0 {
            print("FATAL: scene reload failed: ", scene::error_string(loaded));
            engine::shutdown();
            exit(1);
        }
        print("scene reloaded from ", SCENE_PATH, " (", rbuf.len, " bytes)");
    } else {
        // Unwritable path: rebuild in memory (the build is deterministic).
        scene::clear();
        i_gltf = scene::asset_add(gltf_path, assets::registry_hash(gltf_path));
        i_sky = 0;
        if sky_ok { i_sky = scene::asset_add(SKY_PATH, assets::registry_hash(SKY_PATH)); }
        ii = 0;
        while ii < tex_paths.len as i32 {
            if tex_paths[ii].path.len > 0 {
                scene::asset_add(tex_paths[ii].path,
                                 assets::registry_hash(tex_paths[ii].path));
            }
            ii += 1;
        }
        scene::environment_set(scene::Environment {
            tex:     i_sky, yaw: 0.0, pitch: 0.0, roll: 0.0, intensity: 1.0,
            cubemap: false,
        });
        r = 0;
        while r < roots {
            build_node(doc, assets::gltf_scene_root(doc, 0, r),
                       scene::ENTITY_NONE, i_gltf, 0);
            r += 1;
        }
        build_lights();
        // The soundscape's sources: the clear() above wiped the
        // pre-save entities — rebind on the fresh rebuild (the stale
        // registry entries sweep on the rebind; the fresh entities get
        // fresh handles).
        if bind_audio_sources() == 0 {
            print("FATAL: audio source rebind failed (entity or 32-pool)");
            engine::shutdown();
            exit(1);
        }
        print("scene rebuilt in memory (no scene file)");
    }

    // --- the bridge: mesh-renderer entities (slot order) <-> glTF draws -----------
    var ents: u32[>..] = [];
    var ne:   i64      = scene::entity_count();
    var ei:   i64      = 0;
    while ei < ne {
        let e = scene::entity_at(ei as u32);
        if (scene::component_mask(e) & scene::COMP_MESH_RENDERER) != 0 {
            ents.push(e);
        }
        ei += 1;
    }

    // --- render setup (only when a swapchain exists) ------------------------------
    var rp_scene = render::RenderPass { handle: 0, error: [] };
    var rp_ldr = render::RenderPass { handle: 0, error: [] };
    var rp_present = render::RenderPass { handle: 0, error: [] };
    var rp_d = render::RenderPass { handle: 0, error: [] };
    var pipe = render::Pipeline { handle: 0, uniform_size: 0, error: [] };
    var pipe_blend = render::Pipeline { handle: 0, uniform_size: 0, error: [] };
    var pipe_d = render::Pipeline { handle: 0, uniform_size: 0, error: [] };
    var pipe_tonemap = render::Pipeline { handle: 0, uniform_size: 0, error: [] };
    var pipe_fxaa = render::Pipeline { handle: 0, uniform_size: 0, error: [] };
    var pipe_sky = render::Pipeline { handle: 0, uniform_size: 0, error: [] };
    var fbh: u64[>..] = [];
    var rb = render::Readback { handle: 0, error: [] };
    var sw: i32 = 0;
    var sh: i32 = 0;
    var rendered = false;
    var draws:   assets::SceneDraw[>..] = [];
    var mats:    assets::Material[>..]  = [];
    var blends:  bool[>..]              = []; // material -> alphaMode BLEND
    var img_tex: u64[>..]               = []; // glTF image index -> texture
    var tex_keep: u64[>..]              = []; // teardown list
    var eq_tex = default<assets::Texture>();
    var env_cube = default<assets::Texture>();
    var samp_eq:   u64      = 0;
    var samp_cube: u64      = 0;
    var samp_alb:  u64      = 0;
    var samp_shadow: u64    = 0;
    var post_samp:  u64     = 0;
    var hdr:       u64      = 0;
    var ldr:       u64      = 0;
    var sun_map:   u64      = 0;
    var spot_map:  u64      = 0;
    var fb_scene_h: u64     = 0;
    var fb_ldr_h:   u64     = 0;
    var fb_sun_h:   u64     = 0;
    var fb_spot_h:  u64     = 0;
    var sky_tex:   u64[>..] = [0, 0];
    var sky_samp:  u64[>..] = [0, 0];

    if sc.handle != 0 && d.handle != 0 {
        let info = render::info(sc);
        sw = info.width;
        sh = info.height;
        print("swapchain: ", sw, "x", sh, " · ", info.image_count,
              " images · fmt ", info.format);
        let fmt = info.format;

        // The pipelines (R-DEMO-4's full stack in one permutation):
        // lights + IBL + shadows; the shadow passes share one depth-only
        // render pass over the two atlases; the post chain reads the HDR
        // scene target into LDR, FXAA presents (02_lit's chain).
        rp_scene = render::render_pass_create_offscreen(d, 97, 126);
        rp_ldr = render::render_pass_create_offscreen(d, 37, 0);
        rp_present = render::render_pass_create(d, fmt, 0);
        rp_d = render::render_pass_create_depth(d, 126);
        pipe = render::mesh_pipeline_lights_ibl_shadows(d, rp_scene);
        pipe_blend = render::mesh_pipeline_lights_ibl_shadows_blend(d,
                                                                    rp_scene);
        pipe_d = render::shadow_depth_pipeline(d, rp_d);
        pipe_tonemap = render::post_tonemap_pipeline(d, rp_ldr);
        pipe_fxaa = render::post_fxaa_pipeline(d, rp_present);
        pipe_sky = render::sky_pipeline(d, rp_scene);
        rendered = rp_scene.handle != 0 && rp_ldr.handle != 0
                && rp_present.handle != 0 && rp_d.handle != 0
                && pipe.handle != 0 && pipe_d.handle != 0
                && pipe_blend.handle != 0
                && pipe_tonemap.handle != 0 && pipe_fxaa.handle != 0
                && pipe_sky.handle != 0;

        // The targets: the HDR scene target, the LDR post target, the
        // swapchain depth, the sun's cascade atlas + the spot atlas.
        hdr = render::texture_create_color(d, info.width, info.height, 97);
        ldr = render::texture_create_color(d, info.width, info.height, 37);
        let depth_scene = render::texture_create_depth(d, info.width,
                                                       info.height);
        sun_map = render::texture_create_depth(d, atlas as i32,
                                               atlas as i32);
        spot_map = render::texture_create_depth(d, SPOT_ATLAS as i32,
                                                SPOT_ATLAS as i32);
        tex_keep.push(hdr);
        tex_keep.push(ldr);
        tex_keep.push(depth_scene);
        tex_keep.push(sun_map);
        tex_keep.push(spot_map);
        var fb_scene = render::Framebuffer { handle: 0, error: [] };
        var fb_ldr = render::Framebuffer { handle: 0, error: [] };
        var fb_sun = render::Framebuffer { handle: 0, error: [] };
        var fb_spot = render::Framebuffer { handle: 0, error: [] };
        if hdr != 0 && ldr != 0 && depth_scene != 0 && sun_map != 0
                && spot_map != 0 {
            fb_scene = render::framebuffer_create_offscreen(d, rp_scene, hdr,
                                                            depth_scene,
                                                            info.width,
                                                            info.height);
            fb_ldr = render::framebuffer_create_offscreen(d, rp_ldr, ldr, 0,
                                                          info.width,
                                                          info.height);
            fb_sun = render::framebuffer_create_depth(d, rp_d, sun_map,
                                                      atlas as i32,
                                                      atlas as i32);
            fb_spot = render::framebuffer_create_depth(d, rp_d, spot_map,
                                                       SPOT_ATLAS as i32,
                                                       SPOT_ATLAS as i32);
            rendered = rendered && fb_scene.handle != 0
                    && fb_ldr.handle != 0 && fb_sun.handle != 0
                    && fb_spot.handle != 0;
            fb_scene_h = fb_scene.handle;
            fb_ldr_h = fb_ldr.handle;
            fb_sun_h = fb_sun.handle;
            fb_spot_h = fb_spot.handle;
        }

        // The samplers: linear + repeat for the material maps (the glTF
        // default), linear + clamp for the sky pair, nearest + clamp for
        // the shadow atlases (the PCF taps are exact texel reads),
        // linear + clamp for the post chain.
        samp_alb = assets::sampler_create(d.handle, assets::FILTER_LINEAR,
                                          assets::FILTER_LINEAR,
                                          assets::WRAP_REPEAT,
                                          assets::WRAP_REPEAT, 1);
        samp_eq = assets::sampler_create(d.handle, assets::FILTER_LINEAR,
                                         assets::FILTER_LINEAR,
                                         assets::WRAP_REPEAT,
                                         assets::WRAP_CLAMP_TO_EDGE, 1);
        samp_cube = assets::sampler_create(d.handle, assets::FILTER_LINEAR,
                                           assets::FILTER_LINEAR,
                                           assets::WRAP_CLAMP_TO_EDGE,
                                           assets::WRAP_CLAMP_TO_EDGE, 1);
        samp_shadow = assets::sampler_create(d.handle,
                      assets::FILTER_NEAREST, assets::FILTER_NEAREST,
                      assets::WRAP_CLAMP_TO_EDGE, assets::WRAP_CLAMP_TO_EDGE,
                      1);
        post_samp = assets::sampler_create(d.handle, assets::FILTER_LINEAR,
                    assets::FILTER_LINEAR, assets::WRAP_CLAMP_TO_EDGE,
                    assets::WRAP_CLAMP_TO_EDGE, 1);
        rendered = rendered && samp_alb != 0 && samp_eq != 0
                && samp_cube != 0 && samp_shadow != 0 && post_samp != 0;

        // The sky + IBL source: the equirect fixture (UNORM — raw bytes
        // are radiance) and its full prefiltered cube chain (01_scene's
        // pin).
        let sky_img = assets::registry_image(SKY_PATH);
        if sky_img.handle != 0 {
            eq_tex = assets::texture_upload(d.handle, sky_img, false, false);
            if eq_tex.handle != 0 { assets::texture_wait(eq_tex); }
            let chain = assets::cube_from_equirect(sky_img, SKY_FACE,
                                                   SKY_LEVELS);
            env_cube = assets::cube_upload(d.handle, chain, SKY_FACE,
                                           SKY_LEVELS, false);
            if env_cube.handle != 0 { assets::texture_wait(env_cube); }
        } else {
            print("ERROR: sky fixture unreadable — ", assets::last_error());
        }

        // The glTF's images -> textures (the tier's directory; sRGB for
        // the base-color role, linear for the data maps — the role came
        // from the materials above). Mips on: the scene minifies hard at
        // distance.
        var zero: u64 = 0;
        ii = 0;
        while ii < assets::gltf_image_count(doc) {
            img_tex.push(zero);
            if tex_paths[ii].path.len > 0 {
                let img = assets::registry_image(tex_paths[ii].path);
                if img.handle != 0 {
                    let t = assets::texture_upload(d.handle, img,
                                                   is_base[ii as i64],
                                                   true);
                    if t.handle != 0 {
                        assets::texture_wait(t);
                        img_tex[ii] = t.handle;
                        tex_keep.push(t.handle);
                    }
                }
            }
            ii += 1;
        }

        // The meshes: one glTF scene walk with uploads (deduped inside).
        draws = assets::gltf_scene_draws(doc, 0, d.handle);
        var upload_ok = draws.len == built;
        var dk: i64 = 0;
        while dk < draws.len {
            if draws[dk].mesh == 0 {
                upload_ok = false;
            } else {
                let gm = default<assets::GpuMesh>();
                gm.handle = draws[dk].mesh;
                if !assets::mesh_wait(gm) { upload_ok = false; }
            }
            dk += 1;
        }

        // The materials (the glTF's own PBR factors + texture slots).
        var mi: i32 = 0;
        while mi < assets::gltf_material_count(doc) {
            let m, ok = assets::gltf_material(doc, mi);
            if !ok { upload_ok = false; }
            mats.push(m);
            blends.push(assets::gltf_material_blends(doc, mi));
            mi += 1;
        }

        // The bridge: entity k <-> draw k (slot order == walk order).
        if ents.len != draws.len {
            print("FATAL: bridge mismatch: ", ents.len, " mesh entities vs ",
                  draws.len, " draws");
            upload_ok = false;
        }

        // The sky singleton, bridged from the scene's Environment record.
        let se = scene::environment_get();
        var env_sky = sky::environment_new();
        env_sky.tex = eq_tex.handle;
        env_sky.samp = samp_eq;
        env_sky.yaw = se.yaw;
        env_sky.pitch = se.pitch;
        env_sky.roll = se.roll;
        env_sky.intensity = se.intensity;
        env_sky.cubemap = se.cubemap;
        sky::set_environment(env_sky);
        if se.tex != 0 && scene::asset_find(SKY_PATH) != se.tex {
            print("WARN: scene env tex ", se.tex, " is not the sky fixture");
        }

        // The fog (R-SKY-4 v1): set once — the frame block reads it per
        // frame (sky::fog()).
        var fg = sky::fog_new();
        fg.color = vec3<f32> { FOG_R, FOG_G, FOG_B };
        fg.density = FOG_DENSITY;
        sky::set_fog(fg);

        // Framebuffers + the golden readback (01_scene's pattern).
        var i: i32 = 0;
        while i < info.image_count {
            var fb = render::framebuffer_create(d, rp_present, sc, i);
            if fb.handle != 0 { fbh.push(fb.handle); }
            i = i + 1;
        }
        rb = render::readback_create(d, sc, sw, sh);
        sky_tex[0] = eq_tex.handle;
        sky_tex[1] = 0;                    // equirect path (cubemap false)
        sky_samp[0] = samp_eq;
        sky_samp[1] = samp_cube;
        rendered = rendered && rb.handle != 0
                && fbh.len == info.image_count && upload_ok
                && eq_tex.handle != 0 && env_cube.handle != 0
                && ents.len == draws.len;
        if !rendered { print("render setup failed — loop runs window-only"); }
    } else {
        print("no swapchain (no Vulkan runtime?) — window-only mode");
    }

    // Windowless runs must fail loudly (the CI golden gate must not pass
    // on a stale golden.ppm); windowed runs degrade like 00/01.
    if !rendered && (engine::headless() || w.handle == 0) {
        print("FATAL: render setup failed in windowless mode");
        engine::shutdown();
        exit(1);
    }
    // The cap: headless runs (CI) and degraded runs must terminate; a
    // rendered windowed run stays uncapped (the manual walk).
    var capped = engine::headless() || !rendered;

    // --- audio: the soundscape half (R-DEMO-9, §12A) --------------------------------
    // The device (auto-degrades to the silent null backend, R-AUDIO-13)
    // -> start -> spatial attach (the phonon HRTF hook when the backend
    // is real, the engine pan otherwise — R-AUDIO-4). The attach posts;
    // the worker applies it on the next callback (the atomic flag —
    // poll, never assume).
    let dev = audio::device_init(0, 0);
    if dev == 0 {
        print("FATAL: audio::device_init failed");
        engine::shutdown();
        exit(1);
    }
    audio::device_start(dev);
    audio::device_spatial_attach(dev);
    var attached = false;
    var guard_ms: i32 = 0;
    while !audio::device_spatial_attached(dev) && guard_ms < 2000 {
        sleep(0.01);
        guard_ms = guard_ms + 10;
    }
    attached = audio::device_spatial_attached(dev);
    print("audio: backend=",
          if audio::device_backend(dev) == audio::DEVICE_BACKEND_REAL
          { "real" } else { "null" },
          " · spatial attach=", if attached { "yes" } else { "no" });

    // The clips (engine-owned buffers — they live until teardown; the
    // demo never frees a clip under a live voice).
    let clip_bed = audio::clip_load(CLIP_BED, 0, 0);
    let clip_shot = audio::clip_load(CLIP_SHOT, 0, 0);
    if clip_bed == 0 || clip_shot == 0 {
        print("FATAL: clip_load failed (run from the repo root — the",
              " fixtures live under test/fixtures/audio/)");
        audio::device_uninit(dev);
        engine::shutdown();
        exit(1);
    }

    // The listener: one, active; its transform rides the camera
    // (R-DEMO-9's camera tie — the per-frame bind in the loop).
    let lis = audio::listener_create();
    if lis == 0 {
        print("FATAL: listener_create failed (pool full?)");
        audio::clip_free(clip_bed);
        audio::clip_free(clip_shot);
        audio::device_uninit(dev);
        engine::shutdown();
        exit(1);
    }
    audio::listener_set_active(lis);

    // The registry clip refresh: the binds rode the pre-save side
    // (R-DEMO-8 — the sources must survive the reload, so the entities
    // are created before the file is written). source_bind is
    // idempotent on a live entity: the same handle comes back, and a
    // non-zero clip refreshes the entry's default clip (the trigger
    // path plays it).
    audio::source_bind(g_ent_bed, clip_bed);
    audio::source_bind(g_ent_col, clip_bed);
    audio::source_bind(g_ent_shot_col, clip_shot);
    audio::source_bind(g_ent_shot_ent, clip_shot);

    // The bed starts on its own (the looping ambient — the survey:
    // clear of occlusion from the spawn and mid-walk; the 40 m window
    // keeps it audible down the whole nave, fading as the walker goes
    // deeper).
    var bed_token: u64 = audio::play_clip(dev, clip_bed, BED_GAIN, 1.0,
                                          true, g_src_bed);
    if bed_token == 0 {
        print("WARN: bed play_clip post failed (ring full?)");
    }

    // --- propagation: the acoustic scene + the CPU sim, on the context
    // the device's spatial attach created (audio::spatial_context — the
    // one-context contract, ADR-15: a second audio::init while the
    // attach is live leaks phonon's process-global state). No context
    // -> the audible core alone (R-AUDIO-13's degradation: the warn +
    // prop=false; the bed + one-shots still play through the engine
    // pan). The scene/sim failures degrade the same way — the audio
    // half never kills the render demo. --------------------------------
    let pctx = audio::spatial_context();
    var prop = pctx != 0;
    var sim: u64 = 0;
    var rev: u64 = 0;
    var ssrc_bed: u64 = 0;
    var ssrc_col: u64 = 0;
    // -1 = "not sampled yet" (0.0 is a real reading — fully occluded).
    var occ_bed: f32 = -1.0;
    var occ_col: f32 = -1.0;
    var zone_rms: f32[3] = [-1.0, -1.0, -1.0];
    var shots_fired: i64 = 0;
    if prop {
        let ascene = build_acoustic(pctx, doc);
        if ascene == 0 {
            print("WARN: acoustic scene unavailable — audible core alone");
            prop = false;
        } else {
            // The sim: a 1 s window at order 1 (the reverb's
            // duration/order MUST match), a modest ray budget (the
            // demo's scale), 8 occlusion samples (the binary raycast is
            // budget-independent — ADR-15).
            sim = audio::sim_create_ex(pctx, ascene, 1, audio::SimParams {
                max_duration: 1.0, max_order: 1, max_num_rays: 64,
                num_diffuse_samples: 2, max_num_occlusion_samples: 8,
                num_bounces: 2, .. });
            if sim == 0 {
                print("WARN: sim_create_ex failed — audible core alone");
                prop = false;
            }
        }
    }
    if prop {
        ssrc_bed = audio::source_create(sim);
        ssrc_col = audio::source_create(sim);
        if ssrc_bed == 0 || ssrc_col == 0 {
            print("WARN: propagation source_create failed — audible",
                  " core alone");
            prop = false;
        } else {
            audio::source_set(sim, ssrc_bed, BED_POS);
            audio::source_set(sim, ssrc_col, COL_POS);
            // The spawn basis is the Listener's default (yaw 0); the
            // first PROP tick sets the camera's full basis.
            audio::set_listener(sim, audio::Listener {
                pos: audio::to_sim(vec3<f64> { SPAWN_X, CAM_Y, SPAWN_Z }),
                .. });
            audio::sim_commit(sim);
            // The reverb renderer — duration/order MATCH the sim's.
            rev = audio::reverb_create(pctx, 48000, 1024, 1.0, 1);
            if rev == 0 {
                print("WARN: reverb_create failed — no reverb path");
            }
        }
    }
    if !prop {
        print("audio: propagation off — audible core only (R-AUDIO-13)");
    }

    // --- physics: the world, the collider set, the character -------------------
    // (R-DEMO-5: the collider set is the base meshes' own triangles,
    // decimated by the collision band; the character is Jolt's
    // CharacterVirtual — the FP camera rides it from the next update on.)
    let world = physics::world_create();
    if world == 0 {
        print("FATAL: physics::world_create failed");
        engine::shutdown();
        exit(1);
    }
    let collider = build_colliders(world, doc);
    if collider == 0 {
        print("FATAL: static collider body refused — walkability off");
        engine::shutdown();
        exit(1);
    }
    var ch = physics::character_create(world,
                 vec3<f64> { SPAWN_X, 0.05, SPAWN_Z },
                 quat<f64> { 0.0, 0.0, 0.0, 1.0 },
                 physics::CharacterParams { radius: CHAR_RADIUS,
                                            half_height: CHAR_HALF_H });
    if ch == 0 {
        print("FATAL: character_create refused");
        engine::shutdown();
        exit(1);
    }

    // --- camera: the FP controller over the window's event stream ----------------
    var cam = camera::camera_new();
    cam.pos = vec3<f64> { CAM_X, CAM_Y, CAM_Z };
    cam.yaw = CAM_YAW;
    cam.far = CAM_FAR;
    var st = camera::fp_new(w.handle, false);
    // Walking is the demo's default mode; fly/no-clip (R-CAM-3's editor
    // mode) is the F toggle below. The eye rides the feet at 1.7 m —
    // the opening pose's eye height, so the golden's framing is the
    // settled character's view.
    st.cfg.fly = false;
    st.cfg.eye_offset = EYE_OFFSET;
    camera::fp_bind_physics(st, world, ch);

    // Input state: held keys (event edges set/clear), the cursor's last
    // position (deltas only while captured; reset on capture changes).
    var held: bool[>..] = [];
    held.resize(KEY_MAX as i64, false);
    var inp = camera::FrameInput { .. };
    var cur_x: f64 = 0.0;
    var cur_y: f64 = 0.0;
    var cur_valid = false;
    var total_dt: f64 = 0.0;

    // The per-draw texture/sampler lists (the LIGHTS_IBL_SHADOWS
    // variant's EIGHT pairs in ascending binding order — albedo,
    // metal-rough, normal, occlusion, emissive, env cube, shadow map,
    // spot atlas; render.goose's pin). The five material pairs refill
    // per draw from the draw's material; the last three are constant.
    var tex8:  u64[>..] = [0, 0, 0, 0, 0, 0, 0, 0];
    var samp8: u64[>..] = [0, 0, 0, 0, 0, 0, 0, 0];
    let def_mat = assets::material_default();
    // The tonemap block: fixed exposure 1.0 (settings.exposure 1 = the
    // v1.1 adaptive mode, a no-op until then) + the ACES curve (0).
    var tframe: f32[4] = [1.0, 0.0, 0.0, 0.0];
    var none64: u64[>..] = [];
    var noneF:  f32[>..] = [];
    var stub4:  f32[4]   = [0.0, 0.0, 0.0, 0.0];

    // --- run: input -> camera -> fits -> shadow passes -> chain -------------------
    engine::run() { dt => {
        total_dt = total_dt + dt;
        if capped && engine::frame_count() >= frame_cap {
            engine::request_close();
        }
        // Input: this frame's event snapshot -> FrameInput (R-INP-7's
        // one-snapshot-per-frame shape; the demo's direct wiring).
        inp = camera::FrameInput { .. };
        let was_captured = st.captured;
        for ev in w.events {
            match ev {
                Key kk => {
                    if kk.key >= 0 && kk.key < KEY_MAX {
                        held[kk.key as i64] = kk.action != 0;
                    }
                    if kk.key == KEY_ESCAPE && kk.action == GLFW_PRESS {
                        inp.capture_pressed = true;
                    }
                    // R-CAM-3's fly/no-clip toggle (the editor mode):
                    // fly off = the character walks (gravity, collision);
                    // fly on = gravity-off flight that still collides.
                    if kk.key == KEY_F && kk.action == GLFW_PRESS {
                        st.cfg.fly = !st.cfg.fly;
                        print(if st.cfg.fly { "fly/no-clip ON" }
                              else { "fly/no-clip OFF — walking" });
                    }
                    // The soundscape's windowed drives (R-DEMO-9): E =
                    // the arcade one-shot; R = the reverb drive at the
                    // camera's current zone (the nearest zone site —
                    // the sim listener steps there for the IR, the
                    // decode rides the camera's basis).
                    if kk.key == KEY_E && kk.action == GLFW_PRESS
                            && prop && rev != 0 {
                        let tok = audio::play_clip(dev, clip_shot, 1.0,
                                                   1.0, false,
                                                   g_src_shot_col);
                        shots_fired = shots_fired + 1;
                        print("oneshot: arcade (E) token=", tok);
                    }
                    if kk.key == KEY_R && kk.action == GLFW_PRESS
                            && prop && rev != 0 {
                        var zi = 0;
                        var best = 1e30;
                        var jz: i64 = 0;
                        while jz < ZONE_N {
                            let dx = cam.pos.x - ZONE_X[jz];
                            if dx * dx < best { best = dx * dx; zi = jz; }
                            jz += 1;
                        }
                        audio::set_listener(sim, audio::Listener {
                            pos: audio::to_sim(
                                vec3<f64> { ZONE_X[zi], ZONE_Y, 0.0 }),
                            .. });
                        audio::sim_commit(sim);
                        let rms = reverb_drive(rev, sim, ssrc_col,
                                               listener_orient_of(cam),
                                               engine::frame_count() as i64);
                        print("reverb zone: ", zone_name(zi), " rms=", rms);
                    }
                },
                MouseButton b => {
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
                _ => {},
            }
        }
        // Axes from the held state (WASD + fly up/down, sprint on Shift).
        if held[KEY_W as i64] { inp.forward = inp.forward + 1.0; }
        if held[KEY_S as i64] { inp.forward = inp.forward - 1.0; }
        if held[KEY_D as i64] { inp.right = inp.right + 1.0; }
        if held[KEY_A as i64] { inp.right = inp.right - 1.0; }
        if held[KEY_SPACE as i64] { inp.up = inp.up + 1.0; }
        if held[KEY_C as i64] { inp.up = inp.up - 1.0; }
        inp.sprint = held[KEY_LSHIFT as i64];
        // The character drives first (camera::update's physics mode),
        // then the tick steps the world — 05_game's order. Headless
        // runs integrate on the fixed step (R-DEMO-7's determinism);
        // windowed runs use the frame's dt.
        let cam_dt = if engine::headless() { FIXED_DT } else { dt };
        camera::update(cam, st, inp, cam_dt);
        physics::tick(world, engine::last_fixed_steps(),
                      engine::fixed_alpha());
        if st.captured != was_captured { cur_valid = false; }

        // --- the soundscape tick (R-DEMO-9) ------------------------------------
        // Windowed: the listener rides the camera (the per-frame bind)
        // + the PROP cadence drives the sim — the occlusion-scaled
        // gains are R-AUDIO-15's game-side trick (no low-pass on the
        // audible path, R-AUDIO-13; the occlusion rides the source's
        // gain, floored so the occluded sources stay faint, never
        // silent). Headless: the scripted drives below — the CI's
        // deterministic twins (the character does NOT move; R-DEMO-7's
        // probes walk physics, the audio CI exercises propagation).
        let af = engine::frame_count() as i64;
        if prop && !engine::headless() && af % PROP_EVERY == 0 {
            audio::listener_bind_camera(lis, cam);
            audio::set_listener(sim, sim_listener_of(cam));
            audio::source_set(sim, ssrc_bed, BED_POS);
            audio::source_set(sim, ssrc_col, COL_POS);
            audio::sim_commit(sim);
            audio::sim_run_direct(sim);
            occ_col = audio::direct_outputs(sim, ssrc_col).occlusion;
            occ_bed = audio::direct_outputs(sim, ssrc_bed).occlusion;
            var stc = audio::AudioSourceState {
                pos: COL_POS,
                gain: COL_GAIN * (OCCL_FLOOR
                        + (1.0 - OCCL_FLOOR) * occ_col),
                max_distance: COL_MAX_DIST, .. };
            audio::source_set(g_src_col, stc);
            var stb = audio::AudioSourceState {
                pos: BED_POS,
                gain: BED_GAIN * (OCCL_FLOOR
                        + (1.0 - OCCL_FLOOR) * occ_bed),
                max_distance: BED_MAX_DIST, .. };
            audio::source_set(g_src_bed, stb);
        }
        if engine::headless() && prop {
            if af == ENT_FRAME {
                let tok = audio::play_clip(dev, clip_shot, 1.0, 1.0,
                                           false, g_src_shot_ent);
                shots_fired = shots_fired + 1;
                print("oneshot: entrance (auto) frame=", af, " token=", tok);
            }
            if af == COL_FRAME {
                let tok = audio::play_clip(dev, clip_shot, 1.0, 1.0,
                                           false, g_src_shot_col);
                shots_fired = shots_fired + 1;
                print("oneshot: arcade (E's twin) frame=", af,
                      " token=", tok);
            }
            if rev != 0 && af >= ZONE_FRAME && af < ZONE_FRAME + ZONE_N {
                let zi = af - ZONE_FRAME;
                // The zone drive: the sim listener AT the zone (the IR
                // reflects the zone's own geometry), the fixed decode
                // orientation (ZONE_ORIENT — determinism over realism).
                audio::set_listener(sim, audio::Listener {
                    pos: audio::to_sim(
                        vec3<f64> { ZONE_X[zi], ZONE_Y, 0.0 }),
                    .. });
                audio::sim_commit(sim);
                zone_rms[zi] = reverb_drive(rev, sim, ssrc_col,
                                            ZONE_ORIENT, af);
                print("reverb zone: ", zone_name(zi), " rms=", zone_rms[zi]);
            }
            if af >= WALK_FRAME && af < WALK_FRAME + WALK_STEPS {
                // The scripted occlusion walk: 1 m/frame down the nave
                // (the survey's series — the CI's deterministic twin of
                // the windowed PROP tick's occlusion readout).
                let x = 11.0 - (af - WALK_FRAME) as f64;
                audio::set_listener(sim, audio::Listener {
                    pos: audio::to_sim(vec3<f64> { x, ZONE_Y, 0.0 }), .. });
                audio::sim_commit(sim);
                audio::sim_run_direct(sim);
                occ_col = audio::direct_outputs(sim, ssrc_col).occlusion;
                occ_bed = audio::direct_outputs(sim, ssrc_bed).occlusion;
                print("occ walk: x=", x, " occ=", occ_col,
                      " occ_bed=", occ_bed);
            }
        }

        let idx = engine::frame_image_index();
        // The render is GUARDED, not early-returned (02_lit's pattern —
        // a block's bare `return` exits main, not the frame).
        if rendered && idx >= 0 && idx < fbh.len {
            render::stats_reset();
            scene::world_update();

            let W = sc.width as i64;
            let H = sc.height as i64;
            let view = camera::view(cam);
            let proj = camera::projection(cam,
                           (sc.width as f64) / (sc.height as f64));
            let vp = mul(proj, view);
            let vf = mat4_f32(view);
            let pf = mat4_f32(proj);

            // The fits — ONE result feeds each atlas's depth pass AND
            // the frame block's shadow regions (02_lit's invariant).
            let toward = normalize(vec3<f64> { SUN_X, SUN_Y, SUN_Z });
            let cv = scene::cascade_fit(view, proj, toward, cascades,
                                        map_size, const_bias, slope_scale);
            let slots, dropped = scene::spot_shadow_pack(vp, s.light_budget,
                                                         scene::SPOT_SHADOW_SLOTS,
                                                         SPOT_ATLAS, SPOT_TILES,
                                                         const_bias, slope_scale);
            if dropped > 0 {
                print("WARN: ", dropped, " spot light(s) dropped (budget)");
            }

            // The light block at the settings' budget, zero-padded to
            // the shader's full permutation size (02_lit's shape).
            var lights = scene::light_list_build(vp, s.light_budget);
            while lights.len < 136 { lights.push(0.0); }

            let camf = vec3<f32> { cam.pos.x as f32, cam.pos.y as f32,
                                   cam.pos.z as f32 };
            let frame = frame228_build(vf, pf, camf, cv, slots);

            var fb = render::Framebuffer { handle: fbh[idx as i32], error: [] };

            // --- the sun's cascade atlas: one draw group per cascade tile --
            var fb_sun = render::Framebuffer { handle: fb_sun_h, error: [] };
            render::begin_pass(sc, rp_d, fb_sun, 0, 0,
                               atlas as u32, atlas as u32, 0.0, 0.0, 0.0, 1.0);
            render::pipeline_new_frame(pipe_d);
            var c: i64 = 0;
            while c < cv.count {
                var sframe: f32[20] = [0.0; 20];
                var r: i64 = 0;
                while r < 4 {
                    let col4 = cv.vps[c * 4 + r];
                    sframe[r * 4] = col4.x as f32;
                    sframe[r * 4 + 1] = col4.y as f32;
                    sframe[r * 4 + 2] = col4.z as f32;
                    sframe[r * 4 + 3] = col4.w as f32;
                    r += 1;
                }
                sframe[16] = cv.params[c * 4 + 0];
                sframe[17] = cv.params[c * 4 + 1];
                sframe[18] = cv.params[c * 4 + 2];
                sframe[19] = cv.params[c * 4 + 3];
                // Cascade k rides tile (k % 2, k / 2) (02_lit's pin).
                let col = c % 2;
                let row = c / 2;
                render::set_viewport_scissor(sc, (col * map_size) as i32,
                                             (row * map_size) as i32,
                                             map_size as u32, map_size as u32);
                var dk: i64 = 0;
                while dk < draws.len {
                    let wt, wok = scene::world_transform_get(ents[dk]);
                    if wok && draws[dk].mesh != 0
                            && !is_blended(blends[..], draws[dk].material) {
                        render::draw_mesh(sc, pipe_d, draws[dk].mesh, stub4,
                                          sframe, none64, none64,
                                          mat4_f32(wt.matrix), noneF);
                    }
                    dk += 1;
                }
                c += 1;
            }
            render::end_pass(sc);

            // --- the spot atlas: one draw group per ACTIVE slot --------------
            var fb_spot = render::Framebuffer { handle: fb_spot_h, error: [] };
            render::begin_pass(sc, rp_d, fb_spot, 0, 0,
                               SPOT_ATLAS as u32, SPOT_ATLAS as u32,
                               0.0, 0.0, 0.0, 1.0);
            render::pipeline_new_frame(pipe_d);
            var sl: i64 = 0;
            while sl < scene::SPOT_SHADOW_SLOTS {
                let frac = slots[80 + sl * 4 + 2];
                if frac > 0.0 {
                    let col = sl % SPOT_TILES;
                    let row = sl / SPOT_TILES;
                    let edge = (SPOT_ATLAS / SPOT_TILES) as i32;
                    render::set_viewport_scissor(sc, (col as i32) * edge,
                                                 (row as i32) * edge,
                                                 edge as u32, edge as u32);
                    var sframe: f32[20] = [0.0; 20];
                    var r: i64 = 0;
                    while r < 16 { sframe[r] = slots[sl * 16 + r]; r += 1; }
                    sframe[16] = slots[64 + sl * 4 + 0];
                    sframe[17] = slots[64 + sl * 4 + 1];
                    sframe[18] = slots[64 + sl * 4 + 2];
                    sframe[19] = slots[64 + sl * 4 + 3];
                    var dk: i64 = 0;
                    while dk < draws.len {
                        let wt, wok = scene::world_transform_get(ents[dk]);
                        if wok && draws[dk].mesh != 0
                                && !is_blended(blends[..], draws[dk].material) {
                            render::draw_mesh(sc, pipe_d, draws[dk].mesh,
                                              stub4, sframe, none64, none64,
                                              mat4_f32(wt.matrix), noneF);
                        }
                        dk += 1;
                    }
                }
                sl += 1;
            }
            render::end_pass(sc);

            // The atlases' write -> read dependencies before sampling.
            render::barrier_depth_read(sc, sun_map);
            render::barrier_depth_read(sc, spot_map);

            // --- the scene pass: sky first (depth off), then the meshes ----
            var fb_scene = render::Framebuffer { handle: fb_scene_h, error: [] };
            render::begin_pass(sc, rp_scene, fb_scene, 0, 0,
                               W as u32, H as u32, 0.0, 0.0, 0.0, 1.0);
            let inv_vp = f32x16_to_mat4f32(mat4_f32(inverse(mul(proj, view))));
            let blk = sky::sky_block(inv_vp, camf, sky::environment());
            render::draw_sky(sc, pipe_sky, blk, sky_tex, sky_samp);
            render::pipeline_new_frame(pipe);
            render::pipeline_new_frame(pipe_blend);
            tex8[5] = env_cube.handle;
            tex8[6] = sun_map;
            tex8[7] = spot_map;
            samp8[5] = samp_cube;
            samp8[6] = samp_shadow;
            samp8[7] = samp_shadow;
            // Opaque first, then the blended decals over them.
            var layer: i32 = 0;
            while layer < 2 {
            var dk: i64 = 0;
            while dk < draws.len {
                let wt, wok = scene::world_transform_get(ents[dk]);
                if wok && draws[dk].mesh != 0
                        && is_blended(blends[..], draws[dk].material)
                           == (layer == 1) {
                    let m = draws[dk].material;
                    var matp = def_mat.params;
                    tex8[0] = 0; samp8[0] = 0;
                    tex8[1] = 0; samp8[1] = 0;
                    tex8[2] = 0; samp8[2] = 0;
                    tex8[3] = 0; samp8[3] = 0;
                    tex8[4] = 0; samp8[4] = 0;
                    if m >= 0 && m < mats.len as i32 {
                        matp = mats[m].params;
                        var slot_i: i64 = 0;
                        // The five 2D pairs, in binding order.
                        while slot_i < 5 {
                            let ti = mats[m].tex.base_color as i64;
                            var pick: i64 = 0;
                            if slot_i == 0 { pick = ti; }
                            if slot_i == 1 { pick = mats[m].tex.metal_rough as i64; }
                            if slot_i == 2 { pick = mats[m].tex.normal as i64; }
                            if slot_i == 3 { pick = mats[m].tex.occlusion as i64; }
                            if slot_i == 4 { pick = mats[m].tex.emissive as i64; }
                            if pick >= 0 && pick < img_tex.len as i64
                                    && img_tex[pick] != 0 {
                                tex8[slot_i] = img_tex[pick];
                                samp8[slot_i] = samp_alb;
                            }
                            slot_i += 1;
                        }
                    }
                    if layer == 0 {
                        render::draw_mesh_ex(sc, pipe, draws[dk].mesh,
                                  mode, matp, frame, tex8, samp8,
                                  mat4_f32(wt.matrix), lights);
                    } else {
                        render::draw_mesh_ex(sc, pipe_blend, draws[dk].mesh,
                                  mode, matp, frame, tex8, samp8,
                                  mat4_f32(wt.matrix), lights);
                    }
                }
                dk += 1;
            }
            layer += 1;
            }
            render::end_pass(sc);

            // --- the post chain: tonemap -> FXAA -> present (02_lit's chain) --
            render::barrier_color_read(sc, hdr);
            var fb_ldr = render::Framebuffer { handle: fb_ldr_h, error: [] };
            var tex1:  u64[>..] = [hdr];
            var samp1: u64[>..] = [post_samp];
            render::begin_pass(sc, rp_ldr, fb_ldr, 0, 0,
                               W as u32, H as u32, 0.0, 0.0, 0.0, 1.0);
            render::pipeline_new_frame(pipe_tonemap);
            render::draw_post(sc, pipe_tonemap, tframe, tex1, samp1);
            render::end_pass(sc);

            render::barrier_color_read(sc, ldr);
            let fframe = render::fxaa_frame(s, W as i32, H as i32);
            var tex2:  u64[>..] = [ldr];
            var samp2: u64[>..] = [post_samp];
            render::begin_pass(sc, rp_present, fb, 0, 0,
                               W as u32, H as u32, 0.0, 0.0, 0.0, 1.0);
            render::pipeline_new_frame(pipe_fxaa);
            render::draw_post(sc, pipe_fxaa, fframe, tex2, samp2);
            render::end_pass(sc);

            render::readback_record(rb, sc, idx as i32);

            // The stats overlay data (M6's profiler source): every 60.
            let fc = engine::frame_count();
            if fc % 60 == 0 {
                var stt = render::RenderStats { draw_calls: 0, triangles: 0,
                                                vertices: 0 };
                render::stats_get(stt);
                print("stats: ", stt.draw_calls, " draws · ", stt.triangles,
                      " tris · ", stt.vertices, " verts");
            }
        }
    } };
    print("frames: ", engine::frame_count(), " · sim time: ", total_dt);
    if total_dt > 0.0 {
        print("avg fps: ", (engine::frame_count()) / total_dt,
              " (informational)");
    }

    // --- the R-DEMO-7 checkpoint probes (headless only) --------------------------
    // Teleport the character to each CP of the recorded route, settle on
    // the fixed step, record position + collision state. Teleport-based
    // (the conservative choice — a walk would couple the input timing to
    // the physics; see the PROBE_* constants). Runs AFTER the frame loop:
    // the golden was recorded inside it and the character renders
    // nowhere, so the probes touch neither the golden nor the audio
    // script (which is also finished — the loop is done). The PROBE
    // lines are the CI's gate (tools/verify_sponza_run.py parses them
    // with its own copy of the bands); the demo-side ok= flag is the
    // immediate feedback. Windowed runs skip the probes entirely (the
    // player's character is theirs).
    if engine::headless() {
        var pi: i64 = 0;
        var pok: i64 = 0;
        while pi < CP_N {
            physics::character_teleport(world, ch,
                vec3<f64> { CP_X[pi], PROBE_DROP, CP_Z[pi] });
            var k: i64 = 0;
            while k < PROBE_SETTLE {
                physics::character_move(world, ch, FIXED_DT,
                    vec3<f64> { 0.0, 0.0, 0.0 },
                    physics::MoveParams { .. });
                k += 1;
            }
            let p = physics::character_get_position(world, ch);
            let g = physics::character_get_ground_state(world, ch);
            let ok = p.x >= CP_X[pi] - PROBE_TOL
                  && p.x <= CP_X[pi] + PROBE_TOL
                  && p.z >= CP_Z[pi] - PROBE_TOL
                  && p.z <= CP_Z[pi] + PROBE_TOL
                  && p.y >= PROBE_Y_LO && p.y <= PROBE_Y_HI
                  && g == physics::GROUND_ON_GROUND;
            if ok { pok = pok + 1; }
            print("PROBE i=", pi, " x=", p.x, " y=", p.y, " z=", p.z,
                  " ground=", g, " ok=", if ok { 1 } else { 0 });
            pi += 1;
        }
        // Back to the spawn (hygiene: the world's record ends sane).
        physics::character_teleport(world, ch,
            vec3<f64> { SPAWN_X, PROBE_DROP, SPAWN_Z });
        print("PROBE_DONE n=", CP_N, " ok=", pok);
    }

    // --- the audio summary (the headless CI gate's line) -------------------------
    // 06_audio's shape. Deterministic across runs (verified twice):
    // the walk's occlusion series, the golden, shots/prop/bed. NOT
    // pinned (06_audio's convention): frames= (the null backend counts
    // wall-clock frames) and the zone RMS (phonon's diffuse sampling
    // varies slightly run to run — informational, the ordering
    // entrance < nave < west is the stable signal).
    {
        let ms = audio::mixer_state(dev);
        print("AUDIO_SUMMARY backend=",
              if audio::device_backend(dev) == audio::DEVICE_BACKEND_REAL
              { "real" } else { "null" },
              " state=",
              if audio::device_state(dev) == audio::DEVICE_STATE_RUNNING
              { "running" } else { "stopped" },
              " frames=", audio::device_frames_rendered(dev),
              " cmds=", audio::device_commands_applied(dev),
              " active=", ms.active_sources,
              " underruns=", ms.underruns,
              " gain=", ms.master_gain,
              " out=",
              if audio::output_mode() == audio::OutputMode.Stereo
              { "stereo" } else { "binaural" },
              " shots=", shots_fired,
              " prop=", if prop { "on" } else { "off" },
              " occ_col=", occ_col,
              " occ_bed=", occ_bed,
              " zone_entrance=", zone_rms[0],
              " zone_nave=", zone_rms[1],
              " zone_west=", zone_rms[2],
              " bed=", if bed_token != 0 { "on" } else { "off" });
    }

    // --- golden screenshot: the last recorded frame -> PPM ------------------------
    if rendered {
        if render::wait_idle(sc, 1000000000) != 0 {
            print("wait_idle: ", render::last_error());
        }
        if render::readback_save_ppm(rb, "golden.ppm") == 0 {
            print("golden screenshot: golden.ppm (", sw, "x", sh, ")");
        } else {
            print("golden screenshot failed: ", render::last_error());
        }
    }

    // --- the validation gate (the CI validation-clean run) ------------------------
    // The DELTA over setup + the render loop (verr0 baselined the ICD
    // enumeration noise above, 02_lit's pattern). A clean M9 render —
    // 3.75M triangles, cascade + spot shadow passes, the HDR post chain,
    // the FXAA present — adds zero validation errors.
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

    // --- teardown: render objects first (no cascade), then the engine -------------
    render::readback_destroy(rb);
    for h in [fb_scene_h, fb_ldr_h, fb_sun_h, fb_spot_h] {
        var fb = render::Framebuffer { handle: h, error: [] };
        render::framebuffer_destroy(fb);
    }
    var i: i64 = 0;
    while i < fbh.len {
        var fb = render::Framebuffer { handle: fbh[i], error: [] };
        render::framebuffer_destroy(fb);
        i += 1;
    }
    var tk: i64 = 0;
    while tk < tex_keep.len {
        var tt = default<assets::Texture>();
        tt.handle = tex_keep[tk];
        assets::texture_destroy(tt);
        tk += 1;
    }
    assets::texture_destroy(eq_tex);
    assets::texture_destroy(env_cube);
    if samp_eq != 0 { assets::sampler_destroy(samp_eq); }
    if samp_cube != 0 { assets::sampler_destroy(samp_cube); }
    if samp_alb != 0 { assets::sampler_destroy(samp_alb); }
    if samp_shadow != 0 { assets::sampler_destroy(samp_shadow); }
    if post_samp != 0 { assets::sampler_destroy(post_samp); }
    var mk: i64 = 0;
    while mk < draws.len {
        let gm = default<assets::GpuMesh>();
        gm.handle = draws[mk].mesh;
        assets::mesh_destroy(gm);   // double-destroy is a safe no-op
        mk += 1;
    }
    render::pipeline_destroy(pipe_sky);
    render::pipeline_destroy(pipe_fxaa);
    render::pipeline_destroy(pipe_tonemap);
    render::pipeline_destroy(pipe_d);
    render::pipeline_destroy(pipe_blend);
    render::pipeline_destroy(pipe);
    render::render_pass_destroy(rp_d);
    render::render_pass_destroy(rp_present);
    render::render_pass_destroy(rp_ldr);
    render::render_pass_destroy(rp_scene);
    assets::registry_unload(gltf_path);
    ii = 0;
    while ii < tex_paths.len as i32 {
        if tex_paths[ii].path.len > 0 { assets::registry_unload(tex_paths[ii].path); }
        ii += 1;
    }
    if sky_ok { assets::registry_unload(SKY_PATH); }
    // The physics: the character first (its body is the controller's),
    // then the world (the static collider set rides it down).
    physics::character_destroy(world, ch);
    physics::world_destroy(world);
    // The audio (06_audio's order): the reverb renderer, then the
    // device (the worker stops; the voices go with it), then the clips
    // (no voice can reference them), then the sources + entities (the
    // registry's entity keys — the R-DEMO-8 survivors), the listener.
    // The acoustic scene + the sim ride the spatial context: there is
    // no sim_destroy and the device owns the context, so they die at
    // process exit (06_audio's comment, verbatim contract).
    if rev != 0 { audio::reverb_destroy(rev); }
    audio::device_uninit(dev);
    audio::clip_free(clip_bed);
    audio::clip_free(clip_shot);
    audio::source_release(g_ent_bed);
    audio::source_release(g_ent_col);
    audio::source_release(g_ent_shot_col);
    audio::source_release(g_ent_shot_ent);
    scene::entity_delete(g_ent_bed);
    scene::entity_delete(g_ent_col);
    scene::entity_delete(g_ent_shot_col);
    scene::entity_delete(g_ent_shot_ent);
    audio::listener_destroy(lis);
    engine::shutdown();
    print("bye");
}