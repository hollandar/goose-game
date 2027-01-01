// Audio backend shim (M9-T1) — see src/include/eng_audio.h for the API
// contract, the threading/sample-format/coordinate decisions (ADR-15),
// and the fallback semantics (R-AUDIO-13).
//
// Two compile shapes, one file:
//   * ENGINE_HAS_PHONON=1 — the real Steam Audio backend (the fetched
//     libphonon, ADR-14's pinned 4.8.1). Every eng_audio_* entry maps to
//     an ipl* call; phonon types never leave this TU.
//   * otherwise — the explicit fallback: creates fail with
//     ENG_AUDIO_STATUS_NO_BACKEND, renders report the same status. The
//     symbols still exist, so every program linking engine_native builds
//     and runs everywhere (fresh-clone job; machines without the fetch).
//
// Handles: (type << 32) | (slot + 1), 0 invalid. A flat 256-slot table —
// no allocation, no decoding by callers (the eng_jolt_* rule). Slot
// state is global and the API is single-caller by contract (ADR-15: the
// engine's audio module owns the worker thread; nothing here is locked).

#include "eng_audio.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// --- Shared (both backends) -------------------------------------------------------

static _Thread_local uint64_t g_last_error = ENG_AUDIO_STATUS_OK;

static void set_error(uint64_t status)
{
    g_last_error = status;
}

uint64_t eng_audio_last_error(void)
{
    return g_last_error;
}

// The ADR-15 spike defaults, byte-for-byte the pre-M9-T4 hardcoded
// simulator (M9-T4 c2). The Goose mirror's field defaults (audio.goose's
// SimParams / EngAudioSimParamsRaw) must match these. Backend-agnostic
// (pure data init): both build shapes define it — the fallback shape
// needs it too, because the test binaries reference it from their
// phonon-suite sections (M9-T5 c1 found the phonon-only definition
// broke the fallback link).
void eng_audio_sim_params_init(eng_audio_sim_params *p)
{
    if (!p)
        return;
    p->max_duration = 2.0f;
    p->irradiance_min_distance = 1.0f;
    p->max_order = 1;
    p->max_num_sources = 32;
    p->max_num_rays = 100;
    p->num_diffuse_samples = 8;
    p->max_num_occlusion_samples = 16;
    p->ray_batch_size = 32;
    p->num_bounces = 8;
}

// Bake-params defaults (M9-T5 c3): same shape of function — backend-
// agnostic pure data, both build shapes define it. The reflections
// starting point matches the sim's default budget (2 s windows — baked
// IRs must fit the runtime reverb window, order 1); the pathing
// defaults suit a small interior (the editor bakes tune per project).
// Both structs are padding-free like eng_audio_sim_params (the Goose
// mirror lands with the bake commands — M9-T5 c4).
_Static_assert(sizeof(eng_audio_reflections_bake_params) == 64,
               "eng_audio_reflections_bake_params must stay padding-free (Goose mirror)");
_Static_assert(sizeof(eng_audio_path_bake_params) == 24,
               "eng_audio_path_bake_params must stay padding-free (Goose mirror)");

void eng_audio_reflections_bake_params_init(eng_audio_reflections_bake_params *p)
{
    if (!p)
        return;
    p->simulated_duration = 2.0f;
    p->saved_duration = 2.0f;
    p->irradiance_min_distance = 1.0f;
    p->endpoint[0] = 0.0f;
    p->endpoint[1] = 0.0f;
    p->endpoint[2] = 0.0f;
    p->endpoint[3] = 0.0f;
    p->order = 1;
    p->num_rays = 32;
    p->num_diffuse_samples = 4;
    p->num_bounces = 4;
    p->ray_batch_size = 32;
    p->bake_batch_size = 4;
    p->num_threads = 1;
    p->variation = ENG_AUDIO_BAKE_VARIATION_REVERB;
    p->bake_flags = ENG_AUDIO_BAKE_FLAGS_CONVOLUTION;
}

void eng_audio_path_bake_params_init(eng_audio_path_bake_params *p)
{
    if (!p)
        return;
    p->radius = 0.5f;
    p->threshold = 0.5f;
    p->vis_range = 10.0f;
    p->path_range = 10.0f;
    p->num_samples = 2;
    p->num_threads = 1;
}

// Layout pin (the eng_jolt_character_params precedent): the Goose
// mirror structs are layout-identical to this — 9 plain values,
// f32s first, no padding anywhere.
_Static_assert(sizeof(eng_audio_sim_params) == 36,
               "eng_audio_sim_params must stay padding-free (Goose mirror)");

#ifdef ENGINE_HAS_PHONON

#include "phonon.h"
// The header's flat [3] band arrays (materials, air absorption) assume
// the standard 3-band build; the octave-band variant (11) is an opt-in
// phonon build we never link (ADR-15). Fail the build, not the runtime.
_Static_assert(IPL_NUM_BANDS == 3,
               "eng_audio assumes the standard 3-band phonon build "
               "(IPL_ENABLE_OCTAVE_BANDS must stay undefined)");

// --- Object registry ----------------------------------------------------------------

#define ENG_AUDIO_MAX_OBJECTS 256

// Handle type tags (never decoded by callers — internal only).
#define ENG_AUDIO_T_CTX     1
#define ENG_AUDIO_T_SCENE   2
#define ENG_AUDIO_T_MESH    3
#define ENG_AUDIO_T_SIM     4
#define ENG_AUDIO_T_SOURCE  5
#define ENG_AUDIO_T_EFFECTS 6
#define ENG_AUDIO_T_REVERB  7
#define ENG_AUDIO_T_BATCH   8
#define ENG_AUDIO_T_HRTF     9  // shared HRTF (M9-T3 c3)
#define ENG_AUDIO_T_BINAURAL 10 // per-voice binaural effect (M9-T3 c3)

typedef struct {
    IPLContext ctx;
    int32_t sampling_rate;
    int32_t frame_size;
} CtxObj;

typedef struct {
    IPLSimulator sim;
    int32_t sampling_rate;
    float listener[12];  // right/up/ahead/origin, 3 floats each
    eng_audio_sim_params params;  // the budgets this sim runs with (M9-T4 c2)
} SimObj;

typedef struct {
    IPLSource source;
    float pos[3];
} SourceObj;

typedef struct {
    IPLHRTF hrtf;
    IPLDirectEffect direct;
    IPLPanningEffect panning;
    IPLBinauralEffect binaural;
} EffectsObj;

typedef struct {
    IPLReflectionEffect reflection;
    IPLAmbisonicsDecodeEffect decode;
    IPLHRTF hrtf;
    float duration;
    int32_t order;
    int32_t num_channels;  // (order+1)^2
    int32_t ir_size;       // ceil(duration * sampling_rate)
    int32_t frame_size;    // the create-time processing frame (M9-T5 c2:
                           // render/decode enforce it — phonon's effects
                           // overrun smaller buffers, see below)
} ReverbObj;

typedef struct {
    IPLProbeBatch batch;
    uint64_t ctx;  // the context this batch belongs to (bake save/load)
    float bake_progress;  // last value phonon's progress callback reported
                          // (M9-T5 c3; written during a bake, read by the
                          // poller — the single-caller contract covers it)
    uint64_t hashes[3];   // container hash block [scene, material, settings]
                          // (M9-T5 c4's stale detection; loaded batches
                          // only — created batches carry zeros)
} BatchObj;

// Shared HRTF (M9-T3 c3): created once, referenced by every per-voice
// binaural effect. The rate/frame are kept for the create-time record
// (binaural_create validates its own settings against them).
typedef struct {
    IPLHRTF hrtf;
    int32_t sampling_rate;
    int32_t frame_size;
} HrtfObj;

// Per-voice binaural effect (M9-T3 c3): one convolution instance per
// voice; frame_size is the block size render enforces (phonon's
// overlap-add hard requirement). The shared HRTF handle is kept for the
// render params (the same p.hrtf shape render_binaural uses); the
// destroy-before-hrtf contract (eng_audio.h) keeps it valid.
typedef struct {
    IPLBinauralEffect fx;
    IPLHRTF hrtf;
    int32_t frame_size;
} BinauralObj;

// Mesh slot (M9-T4 c1): the shim owns copies of the input arrays.
// phonon.h does not document whether iplStaticMeshCreate copies its
// inputs, and the engine's contract must not depend on undocumented
// backend behavior (R-AUDIO-1) — so the conservative contract (ADR-15
// §2) becomes the shim's own guarantee: the caller may free its arrays
// as soon as mesh_add returns, and the copies live until the slot is
// released (mesh_release / scene_destroy / the shutdown sweep — c4).
// `scene` is the creating scene's SLOT handle (not the raw IPLScene):
// mesh_release resolves it to detach the mesh from the scene before
// the phonon release (the documented Remove-before-Release order),
// and scene_destroy sweeps the meshes that reference it — so a mesh
// slot can never outlive its scene's slot under a reused handle.
typedef struct {
    IPLStaticMesh mesh;
    uint64_t  scene;    // creating scene's slot handle (mesh_release)
    float*    verts;    // num_verts * 3 floats   (owned)
    int32_t*  tris;     // num_tris  * 3 indices  (owned)
    float*    mats;     // num_mats  * 7 floats   (owned)
    int32_t*  mat_ids;  // num_tris  indices      (owned)
} MeshObj;

typedef union {
    CtxObj ctx;
    IPLScene scene;
    MeshObj mesh;
    SimObj sim;
    SourceObj source;
    EffectsObj effects;
    ReverbObj reverb;
    BatchObj batch;
    HrtfObj hrtf;
    BinauralObj binaural;
} ObjUnion;

typedef struct {
    ObjUnion obj;
    int32_t type;
    int32_t in_use;
} Slot;

static Slot g_slots[ENG_AUDIO_MAX_OBJECTS];

uint64_t eng_audio_backend(void)
{
    return ENG_AUDIO_BACKEND_PHONON;
}

uint64_t eng_audio_version(void)
{
    return (uint64_t)STEAMAUDIO_VERSION;
}

// Allocate a slot of the given type; returns the handle, 0 when full.
static uint64_t slot_alloc(int32_t type)
{
    for (int32_t i = 0; i < ENG_AUDIO_MAX_OBJECTS; i++) {
        if (!g_slots[i].in_use) {
            memset(&g_slots[i], 0, sizeof(g_slots[i]));
            g_slots[i].in_use = 1;
            g_slots[i].type = type;
            return ((uint64_t)type << 32) | (uint64_t)(i + 1);
        }
    }
    set_error(ENG_AUDIO_STATUS_INIT_FAILED);
    return 0;
}

// Free one mesh slot (defined with the mesh API below; the shutdown
// sweep and scene_destroy share it).
static void mesh_slot_free(Slot* ms);

// Resolve a handle to its slot, validating type + liveness.
static Slot* slot_get(uint64_t handle, int32_t type)
{
    uint32_t slot = (uint32_t)(handle & 0xFFFFFFFFu);
    if (slot == 0 || slot > (uint32_t)ENG_AUDIO_MAX_OBJECTS)
        return NULL;
    if ((int32_t)(handle >> 32) != type)
        return NULL;
    Slot* s = &g_slots[slot - 1];
    if (!s->in_use || s->type != type)
        return NULL;
    return s;
}

// --- Lifecycle ---------------------------------------------------------------------

// phonon's log sink (M9-T4 c5 — R-AUDIO-13's "explicit error" / the T4
// spec's "log actionable errors"): WARNING and ERROR go to stderr with a
// prefix; INFO/DEBUG are dropped (noise). The device layer logs its own
// degradation to stderr (eng_audio_device.h); this is the backend's
// half — phonon's operational messages (a failed ipl* call, a refused
// setting) become visible instead of silent status codes. phonon calls
// this on its own thread; fprintf to stderr is thread-safe (POSIX) and
// the callback carries no state. The status channel (eng_audio_last_
// error) stays the programmatic surface — this is the human one.
static void eng_audio_phonon_log(IPLLogLevel level, const char* message)
{
    if (level != IPL_LOGLEVEL_WARNING && level != IPL_LOGLEVEL_ERROR)
        return;
    if (!message)
        return;
    fprintf(stderr, "[steam-audio] %s\n", message);
}

uint64_t eng_audio_init(int32_t sampling_rate_in, int32_t frame_size_in)
{
    int32_t sampling_rate = sampling_rate_in > 0 ? sampling_rate_in : 48000;
    int32_t frame_size = frame_size_in > 0 ? frame_size_in : 1024;
    const uint64_t handle = slot_alloc(ENG_AUDIO_T_CTX);
    if (handle == 0)
        return 0;
    Slot* s = slot_get(handle, ENG_AUDIO_T_CTX);

    IPLContextSettings settings;
    memset(&settings, 0, sizeof(settings));
    settings.version = STEAMAUDIO_VERSION;  // the version handshake
    // Log routing (ADR-15): the filtered stderr sink above (c5). The
    // spike ran silent (NULL) while the shim's status codes carried the
    // failures; the device layer owns the engine-log plumbing now, and
    // the backend's actionable messages land here.
    settings.logCallback = eng_audio_phonon_log;
    settings.allocateCallback = NULL;
    settings.freeCallback = NULL;
    // No AUTO enumerator exists: the max level means "phonon picks the
    // best the CPU has" (the guide's default behavior).
    settings.simdLevel = IPL_SIMDLEVEL_AVX512;
    settings.flags = 0;

    IPLContext ctx = NULL;
    if (iplContextCreate(&settings, &ctx) != IPL_STATUS_SUCCESS || ctx == NULL) {
        memset(s, 0, sizeof(*s));
        set_error(ENG_AUDIO_STATUS_INIT_FAILED);
        return 0;
    }
    s->obj.ctx.ctx = ctx;
    s->obj.ctx.sampling_rate = sampling_rate;
    s->obj.ctx.frame_size = frame_size;
    set_error(ENG_AUDIO_STATUS_OK);
    return handle;
}

void eng_audio_shutdown(uint64_t ctx_handle)
{
    Slot* s = slot_get(ctx_handle, ENG_AUDIO_T_CTX);
    if (!s)
        return;
    // Capture the context handle BEFORE the sweep below: the loop clears
    // every live slot — including this CTX slot (default: break + memset)
    // — so reading s->obj.ctx.ctx afterwards would release NULL and leak
    // the context (found by the ASan/LSan spike run: 48+24 bytes from
    // iplContextCreate surviving to exit). Non-const: iplContextRelease
    // NULLs the handle through the pointer.
    IPLContext ctx = s->obj.ctx.ctx;
    // Drop every object still alive: effects/reverb/batches first (they
    // hold context-scoped resources), then meshes/scenes/sources/sims,
    // then the context itself. The standalone HRTFs (M9-T3 c3) go LAST,
    // in their own pass: a binaural effect may hold a reference to its
    // shared HRTF, and that reference must be dropped (with the effect)
    // before the caller's own reference is — the refcount never hits zero
    // under a live referent. (The bundles' internal HRTFs — effects.hrtf
    // / reverb.hrtf — are released within their own cases above: same
    // slot, ordered.)
    for (int32_t i = 0; i < ENG_AUDIO_MAX_OBJECTS; i++) {
        Slot* o = &g_slots[i];
        if (!o->in_use)
            continue;
        switch (o->type) {
        case ENG_AUDIO_T_EFFECTS:
            iplBinauralEffectRelease(&o->obj.effects.binaural);
            iplPanningEffectRelease(&o->obj.effects.panning);
            iplDirectEffectRelease(&o->obj.effects.direct);
            iplHRTFRelease(&o->obj.effects.hrtf);
            break;
        case ENG_AUDIO_T_BINAURAL:
            iplBinauralEffectRelease(&o->obj.binaural.fx);
            break;
        case ENG_AUDIO_T_REVERB:
            iplAmbisonicsDecodeEffectRelease(&o->obj.reverb.decode);
            iplReflectionEffectRelease(&o->obj.reverb.reflection);
            iplHRTFRelease(&o->obj.reverb.hrtf);
            break;
        case ENG_AUDIO_T_BATCH:
            iplProbeBatchRelease(&o->obj.batch.batch);
            break;
        case ENG_AUDIO_T_MESH:
            // Detach-then-release + free the copies (c4's helper —
            // the scene slot may already be cleared by an earlier
            // sweep entry: the detach is skipped, the historical
            // Release-only path). The helper clears the slot; the
            // post-switch memset below is then a no-op.
            mesh_slot_free(o);
            break;
        case ENG_AUDIO_T_SCENE:
            iplSceneRelease(&o->obj.scene);
            break;
        case ENG_AUDIO_T_SOURCE:
            iplSourceRelease(&o->obj.source.source);
            break;
        case ENG_AUDIO_T_SIM:
            iplSimulatorRelease(&o->obj.sim.sim);
            break;
        default:  // ENG_AUDIO_T_HRTF: deferred to the second pass below
            break;
        }
        if (o->type != ENG_AUDIO_T_HRTF)
            memset(o, 0, sizeof(*o));  // the HRTF slot is cleared in pass 2
    }
    for (int32_t i = 0; i < ENG_AUDIO_MAX_OBJECTS; i++) {
        Slot* o = &g_slots[i];
        if (o->in_use && o->type == ENG_AUDIO_T_HRTF) {
            iplHRTFRelease(&o->obj.hrtf.hrtf);
            memset(o, 0, sizeof(*o));
        }
    }
    iplContextRelease(&ctx);
    memset(s, 0, sizeof(*s));
}

// --- Scene + geometry ----------------------------------------------------------------

uint64_t eng_audio_scene_create(uint64_t ctx_handle)
{
    Slot* ctx_slot = slot_get(ctx_handle, ENG_AUDIO_T_CTX);
    if (!ctx_slot) {
        set_error(ENG_AUDIO_STATUS_INVALID_HANDLE);
        return 0;
    }
    const uint64_t handle = slot_alloc(ENG_AUDIO_T_SCENE);
    if (handle == 0)
        return 0;
    IPLSceneSettings settings;
    memset(&settings, 0, sizeof(settings));
    settings.type = IPL_SCENETYPE_DEFAULT;  // phonon's built-in ray tracer
    IPLScene scene = NULL;
    if (iplSceneCreate(ctx_slot->obj.ctx.ctx, &settings, &scene)
            != IPL_STATUS_SUCCESS || scene == NULL) {
        memset(slot_get(handle, ENG_AUDIO_T_SCENE), 0,
               sizeof(Slot));
        set_error(ENG_AUDIO_STATUS_INIT_FAILED);
        return 0;
    }
    slot_get(handle, ENG_AUDIO_T_SCENE)->obj.scene = scene;
    set_error(ENG_AUDIO_STATUS_OK);
    return handle;
}

uint64_t eng_audio_mesh_add(uint64_t scene_handle,
                            EngF32Slice verts, EngI32Slice tris,
                            EngF32Slice materials, EngI32Slice mat_indices)
{
    Slot* scene_slot = slot_get(scene_handle, ENG_AUDIO_T_SCENE);
    if (!scene_slot) {
        set_error(ENG_AUDIO_STATUS_INVALID_HANDLE);
        return 0;
    }
    // Counts derive from the slice lengths (they can never disagree with
    // the pointers); validate the shapes the phonon settings demand.
    const int64_t num_verts = verts.len / 3;
    const int64_t num_tris = tris.len / 3;
    const int64_t num_mats = materials.len / 7;
    if (verts.len % 3 != 0 || tris.len % 3 != 0 || materials.len % 7 != 0
        || mat_indices.len != num_tris
        || verts.len <= 0 || num_tris <= 0 || num_mats <= 0) {
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return 0;
    }
    // Owned copies first (M9-T4 c1): the conservative contract (ADR-15
    // §2 — phonon.h does not document whether iplStaticMeshCreate
    // copies its inputs) becomes the shim's own guarantee, so the
    // caller may free its arrays as soon as mesh_add returns. A malloc
    // failure is a creation failure (the slot_alloc pool-full shape):
    // handle 0 + INIT_FAILED, nothing left allocated.
    const size_t verts_bytes = sizeof(float) * (size_t)num_verts * 3;
    const size_t tris_bytes = sizeof(int32_t) * (size_t)num_tris * 3;
    const size_t mats_bytes = sizeof(float) * (size_t)num_mats * 7;
    const size_t ids_bytes = sizeof(int32_t) * (size_t)num_tris;
    float* c_verts = (float*)malloc(verts_bytes);
    int32_t* c_tris = (int32_t*)malloc(tris_bytes);
    float* c_mats = (float*)malloc(mats_bytes);
    int32_t* c_ids = (int32_t*)malloc(ids_bytes);
    if (!c_verts || !c_tris || !c_mats || !c_ids) {
        free(c_verts);
        free(c_tris);
        free(c_mats);
        free(c_ids);
        set_error(ENG_AUDIO_STATUS_INIT_FAILED);
        return 0;
    }
    memcpy(c_verts, verts.data, verts_bytes);
    memcpy(c_tris, tris.data, tris_bytes);
    memcpy(c_mats, materials.data, mats_bytes);
    memcpy(c_ids, mat_indices.data, ids_bytes);

    const uint64_t handle = slot_alloc(ENG_AUDIO_T_MESH);
    if (handle == 0) {
        free(c_verts);
        free(c_tris);
        free(c_mats);
        free(c_ids);
        return 0;  // slot_alloc set the error (pool full)
    }

    IPLStaticMeshSettings settings;
    memset(&settings, 0, sizeof(settings));
    settings.numVertices = (IPLint32)num_verts;
    settings.numTriangles = (IPLint32)num_tris;
    settings.numMaterials = (IPLint32)num_mats;
    settings.vertices = (IPLVector3*)c_verts;
    settings.triangles = (IPLTriangle*)c_tris;
    settings.materialIndices = (IPLint32*)c_ids;
    settings.materials = (IPLMaterial*)c_mats;

    IPLStaticMesh mesh = NULL;
    if (iplStaticMeshCreate(scene_slot->obj.scene, &settings, &mesh)
            != IPL_STATUS_SUCCESS || mesh == NULL) {
        free(c_verts);
        free(c_tris);
        free(c_mats);
        free(c_ids);
        memset(slot_get(handle, ENG_AUDIO_T_MESH), 0, sizeof(Slot));
        set_error(ENG_AUDIO_STATUS_INIT_FAILED);
        return 0;
    }
    iplStaticMeshAdd(mesh, scene_slot->obj.scene);
    Slot* ms = slot_get(handle, ENG_AUDIO_T_MESH);
    ms->obj.mesh.mesh = mesh;
    ms->obj.mesh.scene = scene_handle;  // for mesh_release's detach
    ms->obj.mesh.verts = c_verts;
    ms->obj.mesh.tris = c_tris;
    ms->obj.mesh.mats = c_mats;
    ms->obj.mesh.mat_ids = c_ids;
    set_error(ENG_AUDIO_STATUS_OK);
    return handle;
}

// Free one mesh slot: detach from the scene (the documented
// Remove-before-Release order — without the detach the scene's own
// reference keeps the mesh propagating AND alive), release the phonon
// mesh, free the owned copies, and clear the slot (the handle dies).
// The scene slot may already be gone (meshes whose scene was destroyed
// are swept by scene_destroy itself, so this is the shutdown-sweep
// path only): then the detach is skipped — the sweep's historical
// Release-without-detach shape, ASan-verified.
static void mesh_slot_free(Slot* ms)
{
    Slot* ss = slot_get(ms->obj.mesh.scene, ENG_AUDIO_T_SCENE);
    if (ss)
        iplStaticMeshRemove(ms->obj.mesh.mesh, ss->obj.scene);
    iplStaticMeshRelease(&ms->obj.mesh.mesh);
    free(ms->obj.mesh.verts);
    free(ms->obj.mesh.tris);
    free(ms->obj.mesh.mats);
    free(ms->obj.mesh.mat_ids);
    memset(ms, 0, sizeof(*ms));
}

void eng_audio_mesh_release(uint64_t mesh_handle)
{
    Slot* ms = slot_get(mesh_handle, ENG_AUDIO_T_MESH);
    if (!ms)
        return;  // dead handle: the destroy-family convention (silent)
    mesh_slot_free(ms);
}

void eng_audio_scene_commit(uint64_t scene_handle)
{
    Slot* s = slot_get(scene_handle, ENG_AUDIO_T_SCENE);
    if (s)
        iplSceneCommit(s->obj.scene);
}

void eng_audio_scene_destroy(uint64_t scene_handle)
{
    Slot* s = slot_get(scene_handle, ENG_AUDIO_T_SCENE);
    if (!s)
        return;
    // The scene owns its meshes (M9-T4 c4): free every mesh slot that
    // references this scene BEFORE the scene goes away — their handles
    // die with it (a later mesh_release is a silent no-op), and the
    // scene's slot handle can never be reused under a live mesh slot
    // (mesh_release's detach would then target the wrong scene). Live
    // handles are unique among slots, so the numeric match is exact.
    for (int32_t i = 0; i < ENG_AUDIO_MAX_OBJECTS; i++) {
        Slot* o = &g_slots[i];
        if (o->in_use && o->type == ENG_AUDIO_T_MESH
            && o->obj.mesh.scene == scene_handle)
            mesh_slot_free(o);
    }
    iplSceneRelease(&s->obj.scene);
    memset(s, 0, sizeof(*s));
}

// --- Simulation ------------------------------------------------------------------------

uint64_t eng_audio_sim_create_ex(uint64_t ctx_handle, uint64_t scene_handle,
                                 int32_t num_threads,
                                 const eng_audio_sim_params *params)
{
    Slot* ctx_slot = slot_get(ctx_handle, ENG_AUDIO_T_CTX);
    Slot* scene_slot = slot_get(scene_handle, ENG_AUDIO_T_SCENE);
    if (!ctx_slot || !scene_slot) {
        set_error(ENG_AUDIO_STATUS_INVALID_HANDLE);
        return 0;
    }
    eng_audio_sim_params p;
    if (params != NULL) {
        p = *params;
    } else {
        eng_audio_sim_params_init(&p);
    }
    // Range validation (the eng_jolt_character_create shape: refuse,
    // never clamp). max_order <= 4 matches reverb_create's supported
    // range (the simulation IR + render path are proven at order 4;
    // the binaural DECODE tops out at order 3 — phonon 4.8.1 crashes
    // at order 4, ENG_AUDIO_DECODE_MAX_ORDER; it also keeps the
    // readout's (order+1)^2 channel math overflow-free).
    if (p.max_duration <= 0.0f || p.irradiance_min_distance < 0.0f
            || p.max_order < 0 || p.max_order > 4
            || p.max_num_sources < 1 || p.max_num_rays < 1
            || p.num_diffuse_samples < 0 || p.max_num_occlusion_samples < 1
            || p.ray_batch_size < 1 || p.num_bounces < 0) {
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return 0;
    }
    const uint64_t handle = slot_alloc(ENG_AUDIO_T_SIM);
    if (handle == 0)
        return 0;

    IPLSimulationSettings settings;
    memset(&settings, 0, sizeof(settings));
    // flags is REQUIRED: 0 simulates nothing (the guide sets it
    // explicitly — direct enables the occlusion path, reflections the
    // IR path).
    settings.flags = IPL_SIMULATIONFLAGS_DIRECT | IPL_SIMULATIONFLAGS_REFLECTIONS;
    settings.sceneType = IPL_SCENETYPE_DEFAULT;
    // Convolution reflections: the simulation IR IS the reflection
    // result (the reverb renderer consumes it directly — no parametric
    // estimation for the spike).
    settings.reflectionType = IPL_REFLECTIONEFFECTTYPE_CONVOLUTION;
    settings.maxNumOcclusionSamples = p.max_num_occlusion_samples;
    settings.maxNumRays = p.max_num_rays;
    settings.numDiffuseSamples = p.num_diffuse_samples;
    settings.maxDuration = p.max_duration;
    settings.maxOrder = p.max_order;
    settings.maxNumSources = p.max_num_sources;  // R-AUDIO-16's active-source budget
    settings.numThreads = num_threads > 0 ? num_threads : 1;
    settings.rayBatchSize = p.ray_batch_size;
    settings.samplingRate = ctx_slot->obj.ctx.sampling_rate;
    settings.frameSize = ctx_slot->obj.ctx.frame_size;

    IPLSimulator sim = NULL;
    if (iplSimulatorCreate(ctx_slot->obj.ctx.ctx, &settings, &sim)
            != IPL_STATUS_SUCCESS || sim == NULL) {
        memset(slot_get(handle, ENG_AUDIO_T_SIM), 0, sizeof(Slot));
        set_error(ENG_AUDIO_STATUS_INIT_FAILED);
        return 0;
    }
    iplSimulatorSetScene(sim, scene_slot->obj.scene);
    Slot* s = slot_get(handle, ENG_AUDIO_T_SIM);
    s->obj.sim.sim = sim;
    s->obj.sim.sampling_rate = ctx_slot->obj.ctx.sampling_rate;
    s->obj.sim.params = p;  // budgets drive every commit (sim_commit)
    // Default listener: identity basis at the origin (camera.goose's
    // yaw-0 axes). The module overwrites this every frame.
    const float identity[12] = { 1, 0, 0,  0, 1, 0,  0, 0, -1,  0, 0, 0 };
    memcpy(s->obj.sim.listener, identity, sizeof(identity));
    set_error(ENG_AUDIO_STATUS_OK);
    return handle;
}

uint64_t eng_audio_sim_create(uint64_t ctx_handle, uint64_t scene_handle,
                              int32_t num_threads)
{
    return eng_audio_sim_create_ex(ctx_handle, scene_handle, num_threads, NULL);
}

uint64_t eng_audio_source_create(uint64_t sim_handle)
{
    Slot* sim_slot = slot_get(sim_handle, ENG_AUDIO_T_SIM);
    if (!sim_slot) {
        set_error(ENG_AUDIO_STATUS_INVALID_HANDLE);
        return 0;
    }
    const uint64_t handle = slot_alloc(ENG_AUDIO_T_SOURCE);
    if (handle == 0)
        return 0;
    IPLSourceSettings settings;
    memset(&settings, 0, sizeof(settings));
    settings.flags = IPL_SIMULATIONFLAGS_DIRECT | IPL_SIMULATIONFLAGS_REFLECTIONS;
    IPLSource source = NULL;
    if (iplSourceCreate(sim_slot->obj.sim.sim, &settings, &source)
            != IPL_STATUS_SUCCESS || source == NULL) {
        memset(slot_get(handle, ENG_AUDIO_T_SOURCE), 0, sizeof(Slot));
        set_error(ENG_AUDIO_STATUS_INIT_FAILED);
        return 0;
    }
    iplSourceAdd(source, sim_slot->obj.sim.sim);
    Slot* s = slot_get(handle, ENG_AUDIO_T_SOURCE);
    s->obj.source.source = source;
    set_error(ENG_AUDIO_STATUS_OK);
    return handle;
}

void eng_audio_source_destroy(uint64_t sim_handle, uint64_t src_handle)
{
    Slot* sim_slot = slot_get(sim_handle, ENG_AUDIO_T_SIM);
    Slot* s = slot_get(src_handle, ENG_AUDIO_T_SOURCE);
    if (!sim_slot || !s)
        return;
    iplSourceRemove(s->obj.source.source, sim_slot->obj.sim.sim);
    iplSourceRelease(&s->obj.source.source);
    memset(s, 0, sizeof(*s));
}

void eng_audio_sim_set_listener(uint64_t sim_handle,
                                EngF32Slice right, EngF32Slice up,
                                EngF32Slice ahead, EngF32Slice pos)
{
    Slot* s = slot_get(sim_handle, ENG_AUDIO_T_SIM);
    if (!s)
        return;
    if (right.len != 3 || up.len != 3 || ahead.len != 3 || pos.len != 3) {
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return;
    }
    memcpy(s->obj.sim.listener + 0, right.data, 3 * sizeof(float));
    memcpy(s->obj.sim.listener + 3, up.data, 3 * sizeof(float));
    memcpy(s->obj.sim.listener + 6, ahead.data, 3 * sizeof(float));
    memcpy(s->obj.sim.listener + 9, pos.data, 3 * sizeof(float));
    set_error(ENG_AUDIO_STATUS_OK);
}

void eng_audio_source_set(uint64_t sim_handle, uint64_t src_handle,
                          EngF32Slice pos)
{
    (void)sim_handle;
    Slot* s = slot_get(src_handle, ENG_AUDIO_T_SOURCE);
    if (!s)
        return;
    if (pos.len != 3) {
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return;
    }
    memcpy(s->obj.source.pos, pos.data, 3 * sizeof(float));
    set_error(ENG_AUDIO_STATUS_OK);
}

void eng_audio_sim_commit(uint64_t sim_handle)
{
    Slot* s = slot_get(sim_handle, ENG_AUDIO_T_SIM);
    if (!s)
        return;

    // Shared inputs: the listener + the reflection simulation's ray
    // budget — the sim's OWN params (M9-T4 c2): they are per-sim
    // budgets, re-applied on every commit (the defaults are the guide's
    // values, scaled down for the fixture).
    IPLSimulationSharedInputs shared;
    memset(&shared, 0, sizeof(shared));
    shared.listener.right.x = s->obj.sim.listener[0];
    shared.listener.right.y = s->obj.sim.listener[1];
    shared.listener.right.z = s->obj.sim.listener[2];
    shared.listener.up.x = s->obj.sim.listener[3];
    shared.listener.up.y = s->obj.sim.listener[4];
    shared.listener.up.z = s->obj.sim.listener[5];
    shared.listener.ahead.x = s->obj.sim.listener[6];
    shared.listener.ahead.y = s->obj.sim.listener[7];
    shared.listener.ahead.z = s->obj.sim.listener[8];
    shared.listener.origin.x = s->obj.sim.listener[9];
    shared.listener.origin.y = s->obj.sim.listener[10];
    shared.listener.origin.z = s->obj.sim.listener[11];
    shared.numRays = s->obj.sim.params.max_num_rays;
    shared.numBounces = s->obj.sim.params.num_bounces;
    shared.duration = s->obj.sim.params.max_duration;
    shared.order = s->obj.sim.params.max_order;
    shared.irradianceMinDistance = s->obj.sim.params.irradiance_min_distance;
    iplSimulatorSetSharedInputs(s->obj.sim.sim,
        IPL_SIMULATIONFLAGS_DIRECT | IPL_SIMULATIONFLAGS_REFLECTIONS,
        &shared);

    // Per-source inputs: point sources with identity orientation at the
    // stored positions; omnidirectional directivity; RAYCAST occlusion
    // (binary + deterministic — R-AUDIO-15); default attenuation + air
    // absorption models. directFlags must be set explicitly (0 = no
    // direct effects simulated).
    for (int32_t i = 0; i < ENG_AUDIO_MAX_OBJECTS; i++) {
        Slot* o = &g_slots[i];
        if (!o->in_use || o->type != ENG_AUDIO_T_SOURCE)
            continue;
        IPLSimulationInputs inputs;
        memset(&inputs, 0, sizeof(inputs));
        inputs.flags = IPL_SIMULATIONFLAGS_DIRECT
                       | IPL_SIMULATIONFLAGS_REFLECTIONS;
        inputs.directFlags = IPL_DIRECTSIMULATIONFLAGS_DISTANCEATTENUATION
                             | IPL_DIRECTSIMULATIONFLAGS_AIRABSORPTION
                             | IPL_DIRECTSIMULATIONFLAGS_DIRECTIVITY
                             | IPL_DIRECTSIMULATIONFLAGS_OCCLUSION;
        inputs.source.right.x = 1.0f;
        inputs.source.up.y = 1.0f;
        inputs.source.ahead.z = -1.0f;
        inputs.source.origin.x = o->obj.source.pos[0];
        inputs.source.origin.y = o->obj.source.pos[1];
        inputs.source.origin.z = o->obj.source.pos[2];
        inputs.distanceAttenuationModel.type =
            IPL_DISTANCEATTENUATIONTYPE_DEFAULT;
        inputs.airAbsorptionModel.type = IPL_AIRABSORPTIONTYPE_DEFAULT;
        inputs.directivity.dipoleWeight = 0.0f;  // omnidirectional
        inputs.directivity.dipolePower = 1.0f;
        inputs.occlusionType = IPL_OCCLUSIONTYPE_RAYCAST;
        inputs.numOcclusionSamples = s->obj.sim.params.max_num_occlusion_samples;
        inputs.reverbScale[0] = 1.0f;
        inputs.reverbScale[1] = 1.0f;
        inputs.reverbScale[2] = 1.0f;
        iplSourceSetInputs(o->obj.source.source,
            IPL_SIMULATIONFLAGS_DIRECT | IPL_SIMULATIONFLAGS_REFLECTIONS,
            &inputs);
    }
    iplSimulatorCommit(s->obj.sim.sim);
    set_error(ENG_AUDIO_STATUS_OK);
}

void eng_audio_sim_run_direct(uint64_t sim_handle)
{
    Slot* s = slot_get(sim_handle, ENG_AUDIO_T_SIM);
    if (s)
        iplSimulatorRunDirect(s->obj.sim.sim);
}

void eng_audio_sim_run_reflections(uint64_t sim_handle)
{
    Slot* s = slot_get(sim_handle, ENG_AUDIO_T_SIM);
    if (s)
        iplSimulatorRunReflections(s->obj.sim.sim);
}

void eng_audio_source_get_direct(uint64_t sim_handle, uint64_t src_handle,
                                 EngAudioDirectOutputs* out)
{
    if (!out) {
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return;
    }
    memset(out, 0, sizeof(*out));
    Slot* s = slot_get(src_handle, ENG_AUDIO_T_SOURCE);
    if (!s || !slot_get(sim_handle, ENG_AUDIO_T_SIM)) {
        set_error(ENG_AUDIO_STATUS_INVALID_HANDLE);
        return;
    }
    IPLSimulationOutputs outputs;
    memset(&outputs, 0, sizeof(outputs));
    iplSourceGetOutputs(s->obj.source.source, IPL_SIMULATIONFLAGS_DIRECT,
                        &outputs);
    // phonon's convention: 1 = not occluded, 0 = fully occluded
    // (direct_simulator.cpp: raycastOcclusion returns 0/1; the direct
    // effect multiplies the gain by it).
    out->occlusion = outputs.direct.occlusion;
    out->distance_attenuation = outputs.direct.distanceAttenuation;
    out->air_absorption[0] = outputs.direct.airAbsorption[0];
    out->air_absorption[1] = outputs.direct.airAbsorption[1];
    out->air_absorption[2] = outputs.direct.airAbsorption[2];
    out->directivity = outputs.direct.directivity;
    set_error(ENG_AUDIO_STATUS_OK);
}

void eng_audio_source_get_reflections(uint64_t sim_handle, uint64_t src_handle,
                                      EngAudioReflectionOutputs* out)
{
    if (!out) {
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return;
    }
    memset(out, 0, sizeof(*out));
    Slot* s = slot_get(src_handle, ENG_AUDIO_T_SOURCE);
    Slot* sim_slot = slot_get(sim_handle, ENG_AUDIO_T_SIM);
    if (!s || !sim_slot) {
        set_error(ENG_AUDIO_STATUS_INVALID_HANDLE);
        return;
    }
    IPLSimulationOutputs outputs;
    memset(&outputs, 0, sizeof(outputs));
    iplSourceGetOutputs(s->obj.source.source, IPL_SIMULATIONFLAGS_REFLECTIONS,
                        &outputs);
    // The IR itself is opaque (phonon manages it internally — no
    // accessors); validity is what callers can assert, and the
    // dimensions are the simulator's params (M9-T4 c2).
    out->valid = outputs.reflections.ir != NULL ? 1 : 0;
    out->num_channels = (sim_slot->obj.sim.params.max_order + 1)
                        * (sim_slot->obj.sim.params.max_order + 1);
    out->ir_size = (int)ceilf(sim_slot->obj.sim.params.max_duration
                              * (float)sim_slot->obj.sim.sampling_rate);
    set_error(ENG_AUDIO_STATUS_OK);
}

// --- Effects: direct / stereo / HRTF ------------------------------------------------------

uint64_t eng_audio_effects_create(uint64_t ctx_handle, int32_t sampling_rate,
                                  int32_t frame_size)
{
    Slot* ctx_slot = slot_get(ctx_handle, ENG_AUDIO_T_CTX);
    if (!ctx_slot) {
        set_error(ENG_AUDIO_STATUS_INVALID_HANDLE);
        return 0;
    }
    if (sampling_rate <= 0 || frame_size <= 0) {
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return 0;
    }
    const uint64_t handle = slot_alloc(ENG_AUDIO_T_EFFECTS);
    if (handle == 0)
        return 0;
    Slot* s = slot_get(handle, ENG_AUDIO_T_EFFECTS);

    IPLAudioSettings audio;
    audio.samplingRate = sampling_rate;
    audio.frameSize = frame_size;

    // HRTF: phonon's built-in dataset (no SOFA file — ADR-14). Creation
    // is expensive and NOT thread-safe: this call belongs on the audio
    // worker, once (ADR-15).
    IPLHRTFSettings hrtf_settings;
    memset(&hrtf_settings, 0, sizeof(hrtf_settings));
    hrtf_settings.type = IPL_HRTFTYPE_DEFAULT;
    hrtf_settings.volume = 1.0f;
    hrtf_settings.normType = IPL_HRTFNORMTYPE_NONE;
    IPLHRTF hrtf = NULL;
    if (iplHRTFCreate(ctx_slot->obj.ctx.ctx, &audio, &hrtf_settings, &hrtf)
            != IPL_STATUS_SUCCESS || hrtf == NULL) {
        memset(s, 0, sizeof(*s));
        set_error(ENG_AUDIO_STATUS_INIT_FAILED);
        return 0;
    }

    IPLDirectEffectSettings direct_settings;
    memset(&direct_settings, 0, sizeof(direct_settings));
    direct_settings.numChannels = 1;
    IPLDirectEffect direct = NULL;
    if (iplDirectEffectCreate(ctx_slot->obj.ctx.ctx, &audio, &direct_settings,
                              &direct)
            != IPL_STATUS_SUCCESS || direct == NULL) {
        iplHRTFRelease(&hrtf);
        memset(s, 0, sizeof(*s));
        set_error(ENG_AUDIO_STATUS_INIT_FAILED);
        return 0;
    }

    IPLPanningEffectSettings panning_settings;
    memset(&panning_settings, 0, sizeof(panning_settings));
    panning_settings.speakerLayout.type = IPL_SPEAKERLAYOUTTYPE_STEREO;
    panning_settings.speakerLayout.numSpeakers = 2;
    panning_settings.speakerLayout.speakers = NULL;
    IPLPanningEffect panning = NULL;
    if (iplPanningEffectCreate(ctx_slot->obj.ctx.ctx, &audio,
                               &panning_settings, &panning)
            != IPL_STATUS_SUCCESS || panning == NULL) {
        iplDirectEffectRelease(&direct);
        iplHRTFRelease(&hrtf);
        memset(s, 0, sizeof(*s));
        set_error(ENG_AUDIO_STATUS_INIT_FAILED);
        return 0;
    }

    IPLBinauralEffectSettings binaural_settings;
    memset(&binaural_settings, 0, sizeof(binaural_settings));
    binaural_settings.hrtf = hrtf;
    IPLBinauralEffect binaural = NULL;
    if (iplBinauralEffectCreate(ctx_slot->obj.ctx.ctx, &audio,
                                &binaural_settings, &binaural)
            != IPL_STATUS_SUCCESS || binaural == NULL) {
        iplPanningEffectRelease(&panning);
        iplDirectEffectRelease(&direct);
        iplHRTFRelease(&hrtf);
        memset(s, 0, sizeof(*s));
        set_error(ENG_AUDIO_STATUS_INIT_FAILED);
        return 0;
    }

    s->obj.effects.hrtf = hrtf;
    s->obj.effects.direct = direct;
    s->obj.effects.panning = panning;
    s->obj.effects.binaural = binaural;
    set_error(ENG_AUDIO_STATUS_OK);
    return handle;
}

void eng_audio_effects_destroy(uint64_t effects_handle)
{
    Slot* s = slot_get(effects_handle, ENG_AUDIO_T_EFFECTS);
    if (!s)
        return;
    iplBinauralEffectRelease(&s->obj.effects.binaural);
    iplPanningEffectRelease(&s->obj.effects.panning);
    iplDirectEffectRelease(&s->obj.effects.direct);
    iplHRTFRelease(&s->obj.effects.hrtf);
    memset(s, 0, sizeof(*s));
}

// Wrap caller buffers as phonon's planar audio buffers: `in` is one
// plane of num_samples; `out` is num_out_channels contiguous planes.
// The plane-pointer arrays are function-locals (single-caller contract,
// ADR-15 — no shared state, ASan-clean).
typedef struct {
    // 25 planes = (max order 4 + 1)^2 (M9-T5: the old 8-plane store
    // overflowed for reverb renders at order >= 3 — reverb_create
    // accepts order 0..4).
    IPLfloat32* planes[25];
} PlaneStore;

static void make_buffers(const float* in, int64_t num_samples,
                         float* out, int32_t num_out_channels,
                         PlaneStore* in_store, PlaneStore* out_store,
                         IPLAudioBuffer* in_buf, IPLAudioBuffer* out_buf)
{
    in_store->planes[0] = (IPLfloat32*)in;
    in_buf->numChannels = 1;
    in_buf->numSamples = (IPLint32)num_samples;
    in_buf->data = in_store->planes;
    for (int32_t c = 0; c < num_out_channels; c++)
        out_store->planes[c] = out + (int64_t)c * num_samples;
    out_buf->numChannels = num_out_channels;
    out_buf->numSamples = (IPLint32)num_samples;
    out_buf->data = out_store->planes;
}

uint64_t eng_audio_render_direct(uint64_t effects_handle,
                                 float distance_attenuation,
                                 EngF32Slice air_absorption,
                                 float directivity, float occlusion,
                                 uint32_t flags,
                                 EngF32Slice in, EngF32SliceMut out)
{
    Slot* s = slot_get(effects_handle, ENG_AUDIO_T_EFFECTS);
    if (!s) {
        set_error(ENG_AUDIO_STATUS_INVALID_HANDLE);
        return ENG_AUDIO_STATUS_INVALID_HANDLE;
    }
    const int64_t num_samples = in.len;
    if (air_absorption.len != 3 || num_samples <= 0 || out.len != num_samples) {
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return ENG_AUDIO_STATUS_INVALID_ARG;
    }
    PlaneStore in_store, out_store;
    IPLAudioBuffer in_buf, out_buf;
    make_buffers(in.data, num_samples, out.data, 1, &in_store, &out_store,
                 &in_buf, &out_buf);

    IPLDirectEffectParams p;
    memset(&p, 0, sizeof(p));
    p.flags = 0;
    if (flags & ENG_AUDIO_DIRECT_APPLY_DISTANCEATTENUATION)
        p.flags |= IPL_DIRECTEFFECTFLAGS_APPLYDISTANCEATTENUATION;
    if (flags & ENG_AUDIO_DIRECT_APPLY_AIRABSORPTION)
        p.flags |= IPL_DIRECTEFFECTFLAGS_APPLYAIRABSORPTION;
    if (flags & ENG_AUDIO_DIRECT_APPLY_DIRECTIVITY)
        p.flags |= IPL_DIRECTEFFECTFLAGS_APPLYDIRECTIVITY;
    if (flags & ENG_AUDIO_DIRECT_APPLY_OCCLUSION)
        p.flags |= IPL_DIRECTEFFECTFLAGS_APPLYOCCLUSION;
    p.distanceAttenuation = distance_attenuation;
    p.airAbsorption[0] = air_absorption.data[0];
    p.airAbsorption[1] = air_absorption.data[1];
    p.airAbsorption[2] = air_absorption.data[2];
    p.directivity = directivity;
    p.occlusion = occlusion;
    p.transmissionType = IPL_TRANSMISSIONTYPE_FREQINDEPENDENT;

    // Apply never fails (only tail states — both are success); a null
    // effect returns TAILCOMPLETE without touching the buffers.
    iplDirectEffectApply(s->obj.effects.direct, &p, &in_buf, &out_buf);
    set_error(ENG_AUDIO_STATUS_OK);
    return ENG_AUDIO_STATUS_OK;
}

uint64_t eng_audio_render_stereo(uint64_t effects_handle,
                                 EngF32Slice direction,
                                 float spatial_blend,
                                 EngF32Slice in, EngF32SliceMut out)
{
    (void)spatial_blend;  // the panning effect has no blend (header says)
    Slot* s = slot_get(effects_handle, ENG_AUDIO_T_EFFECTS);
    if (!s) {
        set_error(ENG_AUDIO_STATUS_INVALID_HANDLE);
        return ENG_AUDIO_STATUS_INVALID_HANDLE;
    }
    const int64_t num_samples = in.len;
    if (direction.len != 3 || num_samples <= 0 || out.len != 2 * num_samples) {
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return ENG_AUDIO_STATUS_INVALID_ARG;
    }
    PlaneStore in_store, out_store;
    IPLAudioBuffer in_buf, out_buf;
    make_buffers(in.data, num_samples, out.data, 2, &in_store, &out_store,
                 &in_buf, &out_buf);

    IPLPanningEffectParams p;
    memset(&p, 0, sizeof(p));
    // phonon's convention: listener -> source, in the LISTENER's
    // coordinate system (the module does the conversion; the spike's
    // listener basis is identity).
    p.direction.x = direction.data[0];
    p.direction.y = direction.data[1];
    p.direction.z = direction.data[2];

    iplPanningEffectApply(s->obj.effects.panning, &p, &in_buf, &out_buf);
    set_error(ENG_AUDIO_STATUS_OK);
    return ENG_AUDIO_STATUS_OK;
}

uint64_t eng_audio_render_binaural(uint64_t effects_handle,
                                   EngF32Slice direction,
                                   float spatial_blend,
                                   EngF32Slice in, EngF32SliceMut out)
{
    Slot* s = slot_get(effects_handle, ENG_AUDIO_T_EFFECTS);
    if (!s) {
        set_error(ENG_AUDIO_STATUS_INVALID_HANDLE);
        return ENG_AUDIO_STATUS_INVALID_HANDLE;
    }
    const int64_t num_samples = in.len;
    if (direction.len != 3 || num_samples <= 0 || out.len != 2 * num_samples) {
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return ENG_AUDIO_STATUS_INVALID_ARG;
    }
    PlaneStore in_store, out_store;
    IPLAudioBuffer in_buf, out_buf;
    make_buffers(in.data, num_samples, out.data, 2, &in_store, &out_store,
                 &in_buf, &out_buf);

    IPLBinauralEffectParams p;
    memset(&p, 0, sizeof(p));
    p.direction.x = direction.data[0];
    p.direction.y = direction.data[1];
    p.direction.z = direction.data[2];
    // BILINEAR for x86-64; the ARM64 HRTF caveat (#581: nearest-
    // neighbor + spatialBlend 1 — ADR-14) is a module-level concern
    // recorded in ADR-15, not here.
    p.interpolation = IPL_HRTFINTERPOLATION_BILINEAR;
    p.spatialBlend = spatial_blend;
    p.hrtf = s->obj.effects.hrtf;
    p.peakDelays = NULL;

    iplBinauralEffectApply(s->obj.effects.binaural, &p, &in_buf, &out_buf);
    set_error(ENG_AUDIO_STATUS_OK);
    return ENG_AUDIO_STATUS_OK;
}

// --- Per-source binaural: shared HRTF + per-voice effects (M9-T3 c3) --------------------

uint64_t eng_audio_hrtf_create(uint64_t ctx_handle, int32_t sampling_rate,
                               int32_t frame_size)
{
    Slot* ctx_slot = slot_get(ctx_handle, ENG_AUDIO_T_CTX);
    if (!ctx_slot) {
        set_error(ENG_AUDIO_STATUS_INVALID_HANDLE);
        return 0;
    }
    if (sampling_rate <= 0 || frame_size <= 0) {
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return 0;
    }
    const uint64_t handle = slot_alloc(ENG_AUDIO_T_HRTF);
    if (handle == 0)
        return 0;
    Slot* s = slot_get(handle, ENG_AUDIO_T_HRTF);

    IPLAudioSettings audio;
    audio.samplingRate = sampling_rate;
    audio.frameSize = frame_size;

    // The same settings as the effects bundle above: built-in dataset, no
    // normalization, volume 1.0 (the spike's goldens pin this
    // configuration). iplHRTFCreate is ~6-20 ms and NOT thread-safe: this
    // call belongs on the audio worker, once (ADR-15 §5) — which is exactly
    // where the device shim's spatial attach runs it.
    IPLHRTFSettings hrtf_settings;
    memset(&hrtf_settings, 0, sizeof(hrtf_settings));
    hrtf_settings.type = IPL_HRTFTYPE_DEFAULT;
    hrtf_settings.volume = 1.0f;
    hrtf_settings.normType = IPL_HRTFNORMTYPE_NONE;
    IPLHRTF hrtf = NULL;
    if (iplHRTFCreate(ctx_slot->obj.ctx.ctx, &audio, &hrtf_settings, &hrtf)
            != IPL_STATUS_SUCCESS || hrtf == NULL) {
        memset(s, 0, sizeof(*s));
        set_error(ENG_AUDIO_STATUS_INIT_FAILED);
        return 0;
    }

    s->obj.hrtf.hrtf = hrtf;
    s->obj.hrtf.sampling_rate = sampling_rate;
    s->obj.hrtf.frame_size = frame_size;
    set_error(ENG_AUDIO_STATUS_OK);
    return handle;
}

void eng_audio_hrtf_destroy(uint64_t hrtf_handle)
{
    Slot* s = slot_get(hrtf_handle, ENG_AUDIO_T_HRTF);
    if (!s)
        return;  // idempotent for dead handles, silent
    iplHRTFRelease(&s->obj.hrtf.hrtf);
    memset(s, 0, sizeof(*s));
}

uint64_t eng_audio_binaural_create(uint64_t ctx_handle, int32_t sampling_rate,
                                   int32_t frame_size, uint64_t hrtf_handle)
{
    Slot* ctx_slot = slot_get(ctx_handle, ENG_AUDIO_T_CTX);
    if (!ctx_slot) {
        set_error(ENG_AUDIO_STATUS_INVALID_HANDLE);
        return 0;
    }
    Slot* hrtf_slot = slot_get(hrtf_handle, ENG_AUDIO_T_HRTF);
    if (!hrtf_slot) {
        set_error(ENG_AUDIO_STATUS_INVALID_HANDLE);
        return 0;
    }
    if (sampling_rate <= 0 || frame_size <= 0) {
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return 0;
    }
    // The effect's settings must match the shared HRTF's (eng_audio.h's
    // contract): the HRTF was created at one rate/frame, and an effect
    // rendered at another would desynchronize the convolution.
    if (sampling_rate != hrtf_slot->obj.hrtf.sampling_rate ||
        frame_size != hrtf_slot->obj.hrtf.frame_size) {
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return 0;
    }
    const uint64_t handle = slot_alloc(ENG_AUDIO_T_BINAURAL);
    if (handle == 0)
        return 0;
    Slot* s = slot_get(handle, ENG_AUDIO_T_BINAURAL);

    IPLAudioSettings audio;
    audio.samplingRate = sampling_rate;
    audio.frameSize = frame_size;

    // ~11 us against the shared HRTF (vs. the HRTF's own ~6-20 ms): cheap
    // enough for the spatial hook to create lazily on first use, on the
    // worker — one instance per voice, as the per-voice-state contract
    // requires.
    IPLBinauralEffectSettings settings;
    memset(&settings, 0, sizeof(settings));
    settings.hrtf = hrtf_slot->obj.hrtf.hrtf;
    IPLBinauralEffect fx = NULL;
    if (iplBinauralEffectCreate(ctx_slot->obj.ctx.ctx, &audio, &settings, &fx)
            != IPL_STATUS_SUCCESS || fx == NULL) {
        memset(s, 0, sizeof(*s));
        set_error(ENG_AUDIO_STATUS_INIT_FAILED);
        return 0;
    }

    s->obj.binaural.fx = fx;
    s->obj.binaural.hrtf = hrtf_slot->obj.hrtf.hrtf;
    s->obj.binaural.frame_size = frame_size;
    set_error(ENG_AUDIO_STATUS_OK);
    return handle;
}

void eng_audio_binaural_destroy(uint64_t fx_handle)
{
    Slot* s = slot_get(fx_handle, ENG_AUDIO_T_BINAURAL);
    if (!s)
        return;  // idempotent for dead handles, silent
    iplBinauralEffectRelease(&s->obj.binaural.fx);
    memset(s, 0, sizeof(*s));
}

void eng_audio_binaural_reset(uint64_t fx_handle)
{
    Slot* s = slot_get(fx_handle, ENG_AUDIO_T_BINAURAL);
    if (!s)
        return;  // silent for dead handles (the hook's reuse path)
    iplBinauralEffectReset(s->obj.binaural.fx);
}

uint64_t eng_audio_binaural_render(uint64_t fx_handle,
                                   EngF32Slice direction,
                                   float spatial_blend,
                                   EngF32Slice in, EngF32SliceMut out)
{
    Slot* s = slot_get(fx_handle, ENG_AUDIO_T_BINAURAL);
    if (!s) {
        set_error(ENG_AUDIO_STATUS_INVALID_HANDLE);
        return ENG_AUDIO_STATUS_INVALID_HANDLE;
    }
    // phonon's overlap-add convolution hard-requires numSamples ==
    // frameSize: a partial block is a caller error here (the render hook
    // buffers partial tails itself — that is its job, not the shim's).
    const int64_t num_samples = in.len;
    const int64_t frame = (int64_t)s->obj.binaural.frame_size;
    if (direction.len != 3 || num_samples != frame
        || out.len != 2 * frame) {
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return ENG_AUDIO_STATUS_INVALID_ARG;
    }
    PlaneStore in_store, out_store;
    IPLAudioBuffer in_buf, out_buf;
    make_buffers(in.data, num_samples, out.data, 2, &in_store, &out_store,
                 &in_buf, &out_buf);

    IPLBinauralEffectParams p;
    memset(&p, 0, sizeof(p));
    p.direction.x = direction.data[0];
    p.direction.y = direction.data[1];
    p.direction.z = direction.data[2];
    // BILINEAR, the same choice as render_binaural above (the ARM64
    // nearest-neighbor caveat #581 is a module-level concern recorded in
    // ADR-15, not here).
    p.interpolation = IPL_HRTFINTERPOLATION_BILINEAR;
    // Clamped to phonon's documented [0, 1] range (a caller passing 2.0
    // gets the fully-spatialized render, not undefined behavior).
    p.spatialBlend = spatial_blend < 0.0f ? 0.0f
                    : (spatial_blend > 1.0f ? 1.0f : spatial_blend);
    p.hrtf = s->obj.binaural.hrtf;
    p.peakDelays = NULL;

    // Apply never fails (only tail states — both are success); a null
    // effect returns TAILCOMPLETE without touching the buffers.
    iplBinauralEffectApply(s->obj.binaural.fx, &p, &in_buf, &out_buf);
    set_error(ENG_AUDIO_STATUS_OK);
    return ENG_AUDIO_STATUS_OK;
}

// --- Reflections -> reverb rendering -------------------------------------------------------

uint64_t eng_audio_reverb_create(uint64_t ctx_handle, int32_t sampling_rate,
                                 int32_t frame_size,
                                 float duration, int32_t order)
{
    Slot* ctx_slot = slot_get(ctx_handle, ENG_AUDIO_T_CTX);
    if (!ctx_slot) {
        set_error(ENG_AUDIO_STATUS_INVALID_HANDLE);
        return 0;
    }
    if (sampling_rate <= 0 || frame_size <= 0 || duration <= 0.0f
        || order < 0 || order > 4) {
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return 0;
    }
    // The engine's standard processing frame is the floor (M9-T5 c2):
    // phonon 4.8.1's convolution reflection effect SEGVs when created
    // with a frame size <= 512 (verified under ASan; 640..2048 are
    // clean on the tested combos, but the exact failure threshold in
    // (512, 640] is unverified), and ADR-15 §6 pins the context's frame
    // as the shared one (spike: 48 kHz / 1024). Refuse, never crash.
    if (frame_size < 1024) {
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return 0;
    }
    const uint64_t handle = slot_alloc(ENG_AUDIO_T_REVERB);
    if (handle == 0)
        return 0;
    Slot* s = slot_get(handle, ENG_AUDIO_T_REVERB);

    IPLAudioSettings audio;
    audio.samplingRate = sampling_rate;
    audio.frameSize = frame_size;

    IPLHRTFSettings hrtf_settings;
    memset(&hrtf_settings, 0, sizeof(hrtf_settings));
    hrtf_settings.type = IPL_HRTFTYPE_DEFAULT;
    hrtf_settings.volume = 1.0f;
    hrtf_settings.normType = IPL_HRTFNORMTYPE_NONE;
    IPLHRTF hrtf = NULL;
    if (iplHRTFCreate(ctx_slot->obj.ctx.ctx, &audio, &hrtf_settings, &hrtf)
            != IPL_STATUS_SUCCESS || hrtf == NULL) {
        memset(s, 0, sizeof(*s));
        set_error(ENG_AUDIO_STATUS_INIT_FAILED);
        return 0;
    }

    // Convolution reflection effect sized to the simulator's IR window
    // (the guide's pattern: irSize = duration * rate, numChannels =
    // (order+1)^2).
    IPLReflectionEffectSettings reflection_settings;
    memset(&reflection_settings, 0, sizeof(reflection_settings));
    reflection_settings.type = IPL_REFLECTIONEFFECTTYPE_CONVOLUTION;
    reflection_settings.irSize = (IPLint32)ceilf(duration * (float)sampling_rate);
    reflection_settings.numChannels = (order + 1) * (order + 1);
    IPLReflectionEffect reflection = NULL;
    if (iplReflectionEffectCreate(ctx_slot->obj.ctx.ctx, &audio,
                                  &reflection_settings, &reflection)
            != IPL_STATUS_SUCCESS || reflection == NULL) {
        iplHRTFRelease(&hrtf);
        memset(s, 0, sizeof(*s));
        set_error(ENG_AUDIO_STATUS_INIT_FAILED);
        return 0;
    }

    IPLAmbisonicsDecodeEffectSettings decode_settings;
    memset(&decode_settings, 0, sizeof(decode_settings));
    decode_settings.maxOrder = order;
    decode_settings.speakerLayout.type = IPL_SPEAKERLAYOUTTYPE_STEREO;
    decode_settings.speakerLayout.numSpeakers = 2;
    decode_settings.speakerLayout.speakers = NULL;
    decode_settings.hrtf = hrtf;
    IPLAmbisonicsDecodeEffect decode = NULL;
    if (iplAmbisonicsDecodeEffectCreate(ctx_slot->obj.ctx.ctx, &audio,
                                        &decode_settings, &decode)
            != IPL_STATUS_SUCCESS || decode == NULL) {
        iplReflectionEffectRelease(&reflection);
        iplHRTFRelease(&hrtf);
        memset(s, 0, sizeof(*s));
        set_error(ENG_AUDIO_STATUS_INIT_FAILED);
        return 0;
    }

    s->obj.reverb.reflection = reflection;
    s->obj.reverb.decode = decode;
    s->obj.reverb.hrtf = hrtf;
    s->obj.reverb.duration = duration;
    s->obj.reverb.order = order;
    s->obj.reverb.num_channels = (order + 1) * (order + 1);
    s->obj.reverb.ir_size = (IPLint32)ceilf(duration * (float)sampling_rate);
    s->obj.reverb.frame_size = frame_size;
    set_error(ENG_AUDIO_STATUS_OK);
    return handle;
}

void eng_audio_reverb_destroy(uint64_t reverb_handle)
{
    Slot* s = slot_get(reverb_handle, ENG_AUDIO_T_REVERB);
    if (!s)
        return;
    iplAmbisonicsDecodeEffectRelease(&s->obj.reverb.decode);
    iplReflectionEffectRelease(&s->obj.reverb.reflection);
    iplHRTFRelease(&s->obj.reverb.hrtf);
    memset(s, 0, sizeof(*s));
}

uint64_t eng_audio_reverb_render(uint64_t reverb_handle, uint64_t sim_handle,
                                 uint64_t src_handle,
                                 EngF32Slice in, EngF32SliceMut out)
{
    Slot* rev = slot_get(reverb_handle, ENG_AUDIO_T_REVERB);
    Slot* s = slot_get(src_handle, ENG_AUDIO_T_SOURCE);
    if (!rev || !s || !slot_get(sim_handle, ENG_AUDIO_T_SIM)) {
        set_error(ENG_AUDIO_STATUS_INVALID_HANDLE);
        return ENG_AUDIO_STATUS_INVALID_HANDLE;
    }
    const int64_t num_samples = in.len;
    // Partial blocks refuse (M9-T5 c2): phonon 4.8.1's reflection effect
    // over-reads the input when applied with numSamples < the creation
    // frame (verified under ASan); at or above the frame it writes
    // exactly num_channels x numSamples. The same frame-enforcement
    // shape as the binaural path's (eng_audio.h: "a partial block is a
    // caller error").
    if (num_samples <= 0
        || num_samples < (int64_t)rev->obj.reverb.frame_size
        || out.len != (int64_t)rev->obj.reverb.num_channels * num_samples) {
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return ENG_AUDIO_STATUS_INVALID_ARG;
    }
    PlaneStore in_store, out_store;
    IPLAudioBuffer in_buf, out_buf;
    make_buffers(in.data, num_samples, out.data, rev->obj.reverb.num_channels,
                 &in_store, &out_store, &in_buf, &out_buf);

    // The simulation's IR for this source, rendered through the effect
    // (the guide's pattern: copy outputs.reflections, set the channel/
    // IR counts, apply).
    IPLSimulationOutputs outputs;
    memset(&outputs, 0, sizeof(outputs));
    iplSourceGetOutputs(s->obj.source.source, IPL_SIMULATIONFLAGS_REFLECTIONS,
                        &outputs);
    IPLReflectionEffectParams p = outputs.reflections;
    p.numChannels = rev->obj.reverb.num_channels;
    p.irSize = rev->obj.reverb.ir_size;

    iplReflectionEffectApply(rev->obj.reverb.reflection, &p, &in_buf,
                             &out_buf, NULL);
    set_error(ENG_AUDIO_STATUS_OK);
    return ENG_AUDIO_STATUS_OK;
}

// The shared decode body (M9-T5 c2): orientation is a 9-float
// [right, up, ahead] basis or NULL for the identity (head-fixed) case.
// The caller has validated the handle + slice shapes.
static uint64_t reverb_decode_impl(Slot* rev, EngF32Slice in_amb,
                                   EngF32SliceMut out,
                                   const float* orientation)
{
    // Counts derive from the slice lengths: num_samples = out.len / 2
    // (stereo), num_amb = in_amb.len / num_samples — both validated
    // against the reverb handle's own configuration, so no count can
    // disagree with the pointers.
    if (out.len <= 0 || (out.len % 2) != 0) {
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return ENG_AUDIO_STATUS_INVALID_ARG;
    }
    const int64_t num_samples = out.len / 2;
    if (in_amb.len % num_samples != 0) {
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return ENG_AUDIO_STATUS_INVALID_ARG;
    }
    const int64_t num_amb_ch = in_amb.len / num_samples;
    // The ceiling is the binaural-decode range: ENG_AUDIO_DECODE_MAX_ORDER
    // = 3 / 16 planes. (M9-T5 c2 raised the old 8-channel cap — but NOT
    // to reverb_create's full order-4 range: phonon 4.8.1's decode
    // effect crashes at order 4 (infinite recursion -> stack overflow,
    // verified), so order-4 buffers are refused, not crashed into.)
    //
    // The frame floor (M9-T5 c2): phonon 4.8.1's decode effect writes
    // frameSize + numSamples floats into the output when applied with
    // numSamples < the creation frame — the overrun region is additive
    // garbage that smashes whatever follows the buffer (verified with
    // canary probes; this is what corrupted the test VM's stack during
    // c2's bring-up). At or above the frame it writes exactly
    // 2 x numSamples. Partial blocks refuse, like the binaural path.
    if (num_samples <= 0 || num_amb_ch <= 0
        || num_samples < (int64_t)rev->obj.reverb.frame_size
        || num_amb_ch > ENG_AUDIO_DECODE_MAX_PLANES
        || num_amb_ch != (int64_t)rev->obj.reverb.num_channels) {
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return ENG_AUDIO_STATUS_INVALID_ARG;
    }
    // Build the planar input store (num_amb_ch planes) + stereo output.
    IPLfloat32* in_planes[ENG_AUDIO_DECODE_MAX_PLANES];
    for (int64_t c = 0; c < num_amb_ch; c++)
        in_planes[c] = (IPLfloat32*)(in_amb.data + c * num_samples);
    PlaneStore out_store;
    for (int32_t c = 0; c < 2; c++)
        out_store.planes[c] = out.data + (int64_t)c * num_samples;
    IPLAudioBuffer in_buf = { (IPLint32)num_amb_ch, (IPLint32)num_samples,
                              in_planes };
    IPLAudioBuffer out_buf = { 2, (IPLint32)num_samples, out_store.planes };

    IPLAmbisonicsDecodeEffectParams p;
    memset(&p, 0, sizeof(p));
    p.order = rev->obj.reverb.order;
    p.hrtf = rev->obj.reverb.hrtf;
    if (orientation != NULL) {
        // World-fixed field: the listener's basis rotates the decoded
        // stereo (M9-T5 c2). The caller owns unit-ness (set_listener's
        // contract).
        p.orientation.right.x = orientation[0];
        p.orientation.right.y = orientation[1];
        p.orientation.right.z = orientation[2];
        p.orientation.up.x = orientation[3];
        p.orientation.up.y = orientation[4];
        p.orientation.up.z = orientation[5];
        p.orientation.ahead.x = orientation[6];
        p.orientation.ahead.y = orientation[7];
        p.orientation.ahead.z = orientation[8];
    } else {
        // Identity orientation: the sound field stays fixed around the
        // head (the guide's head-fixed case).
        p.orientation.right.x = 1.0f;
        p.orientation.up.y = 1.0f;
        p.orientation.ahead.z = -1.0f;
    }
    p.binaural = IPL_TRUE;

    iplAmbisonicsDecodeEffectApply(rev->obj.reverb.decode, &p, &in_buf,
                                   &out_buf);
    set_error(ENG_AUDIO_STATUS_OK);
    return ENG_AUDIO_STATUS_OK;
}

uint64_t eng_audio_reverb_decode(uint64_t reverb_handle,
                                 EngF32Slice in_amb, EngF32SliceMut out)
{
    Slot* rev = slot_get(reverb_handle, ENG_AUDIO_T_REVERB);
    if (!rev) {
        set_error(ENG_AUDIO_STATUS_INVALID_HANDLE);
        return ENG_AUDIO_STATUS_INVALID_HANDLE;
    }
    return reverb_decode_impl(rev, in_amb, out, NULL);
}

uint64_t eng_audio_reverb_decode_ex(uint64_t reverb_handle,
                                    EngF32Slice in_amb, EngF32SliceMut out,
                                    EngF32Slice orientation)
{
    Slot* rev = slot_get(reverb_handle, ENG_AUDIO_T_REVERB);
    if (!rev) {
        set_error(ENG_AUDIO_STATUS_INVALID_HANDLE);
        return ENG_AUDIO_STATUS_INVALID_HANDLE;
    }
    if (orientation.data == NULL || orientation.len != 9) {
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return ENG_AUDIO_STATUS_INVALID_ARG;
    }
    return reverb_decode_impl(rev, in_amb, out, orientation.data);
}

// --- Ambisonic formats (R-AUDIO-8, M9-T5) -------------------------------------------

int32_t eng_audio_ambisonic_convert(uint64_t ctx_handle, int32_t format_in,
                                    int32_t format_out, int32_t num_channels,
                                    EngF32Slice in, EngF32SliceMut out)
{
    Slot* ctx_slot = slot_get(ctx_handle, ENG_AUDIO_T_CTX);
    if (!ctx_slot) {
        set_error(ENG_AUDIO_STATUS_INVALID_HANDLE);
        return ENG_AUDIO_STATUS_INVALID_HANDLE;
    }
    if ((uint32_t)format_in > ENG_AUDIO_AMBISONIC_FUMA
            || (uint32_t)format_out > ENG_AUDIO_AMBISONIC_FUMA) {
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return ENG_AUDIO_STATUS_INVALID_ARG;
    }
    // num_channels must be a perfect square in [1, 25]: an order-N
    // Ambisonic buffer has (N+1)^2 channels under every scheme
    // (N3D/SN3D/FUMA all share the channel count at a given order).
    if (num_channels < 1 || num_channels > 25) {
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return ENG_AUDIO_STATUS_INVALID_ARG;
    }
    int32_t order = 0;
    while ((order + 1) * (order + 1) < num_channels)
        order++;
    if ((order + 1) * (order + 1) != num_channels) {
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return ENG_AUDIO_STATUS_INVALID_ARG;
    }
    if (in.data == NULL || out.data == NULL || in.len != out.len
            || in.len <= 0 || (in.len % num_channels) != 0) {
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return ENG_AUDIO_STATUS_INVALID_ARG;
    }
    const int64_t num_samples = in.len / num_channels;

    PlaneStore in_store, out_store;
    for (int32_t c = 0; c < num_channels; c++) {
        in_store.planes[c] = (IPLfloat32*)(in.data
                                           + (int64_t)c * num_samples);
        out_store.planes[c] = out.data + (int64_t)c * num_samples;
    }
    IPLAudioBuffer in_buf = { num_channels, (IPLint32)num_samples,
                              in_store.planes };
    IPLAudioBuffer out_buf = { num_channels, (IPLint32)num_samples,
                               out_store.planes };

    // Void-returning pure computation on the caller's buffers (phonon's
    // signature): no error channel to map — the validation above is the
    // whole contract.
    iplAudioBufferConvertAmbisonics(ctx_slot->obj.ctx.ctx,
                                    (IPLAmbisonicsType)format_in,
                                    (IPLAmbisonicsType)format_out,
                                    &in_buf, &out_buf);
    set_error(ENG_AUDIO_STATUS_OK);
    return ENG_AUDIO_STATUS_OK;
}

// --- Versioned baked data --------------------------------------------------------------------

uint64_t eng_audio_probe_batch_create(uint64_t ctx_handle)
{
    Slot* ctx_slot = slot_get(ctx_handle, ENG_AUDIO_T_CTX);
    if (!ctx_slot) {
        set_error(ENG_AUDIO_STATUS_INVALID_HANDLE);
        return 0;
    }
    const uint64_t handle = slot_alloc(ENG_AUDIO_T_BATCH);
    if (handle == 0)
        return 0;
    IPLProbeBatch batch = NULL;
    if (iplProbeBatchCreate(ctx_slot->obj.ctx.ctx, &batch)
            != IPL_STATUS_SUCCESS || batch == NULL) {
        memset(slot_get(handle, ENG_AUDIO_T_BATCH), 0, sizeof(Slot));
        set_error(ENG_AUDIO_STATUS_INIT_FAILED);
        return 0;
    }
    slot_get(handle, ENG_AUDIO_T_BATCH)->obj.batch.batch = batch;
    slot_get(handle, ENG_AUDIO_T_BATCH)->obj.batch.ctx = ctx_handle;
    set_error(ENG_AUDIO_STATUS_OK);
    return handle;
}

void eng_audio_probe_batch_add_probe(uint64_t batch_handle,
                                     EngF32Slice center, float radius)
{
    Slot* s = slot_get(batch_handle, ENG_AUDIO_T_BATCH);
    if (!s)
        return;
    if (center.len != 3) {
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return;
    }
    IPLSphere probe;
    probe.center.x = center.data[0];
    probe.center.y = center.data[1];
    probe.center.z = center.data[2];
    probe.radius = radius;
    iplProbeBatchAddProbe(s->obj.batch.batch, probe);
    set_error(ENG_AUDIO_STATUS_OK);
}

void eng_audio_probe_batch_commit(uint64_t batch_handle)
{
    Slot* s = slot_get(batch_handle, ENG_AUDIO_T_BATCH);
    if (s)
        iplProbeBatchCommit(s->obj.batch.batch);
}

uint64_t eng_audio_probe_batch_num_probes(uint64_t batch_handle)
{
    Slot* s = slot_get(batch_handle, ENG_AUDIO_T_BATCH);
    if (!s) {
        set_error(ENG_AUDIO_STATUS_INVALID_HANDLE);
        return 0;
    }
    return (uint64_t)iplProbeBatchGetNumProbes(s->obj.batch.batch);
}

void eng_audio_probe_batch_destroy(uint64_t batch_handle)
{
    Slot* s = slot_get(batch_handle, ENG_AUDIO_T_BATCH);
    if (!s)
        return;
    iplProbeBatchRelease(&s->obj.batch.batch);
    memset(s, 0, sizeof(*s));
}

uint64_t eng_audio_probe_batch_generate(uint64_t batch_handle,
                                        uint64_t scene_handle,
                                        EngF32Slice bounds_min,
                                        EngF32Slice bounds_max,
                                        float spacing, float height)
{
    Slot* s = slot_get(batch_handle, ENG_AUDIO_T_BATCH);
    Slot* scene_slot = slot_get(scene_handle, ENG_AUDIO_T_SCENE);
    if (!s || !scene_slot) {
        set_error(ENG_AUDIO_STATUS_INVALID_HANDLE);
        return 0;
    }
    // Refuse-not-clamp (the sim_create_ex shape): per-axis min <= max,
    // spacing > 0, height >= 0. The !(x > y) form rejects NaN too.
    if (bounds_min.len != 3 || bounds_max.len != 3
            || !(bounds_min.data[0] <= bounds_max.data[0])
            || !(bounds_min.data[1] <= bounds_max.data[1])
            || !(bounds_min.data[2] <= bounds_max.data[2])
            || !(spacing > 0.0f) || !(height >= 0.0f)) {
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return 0;
    }
    Slot* ctx_slot = slot_get(s->obj.batch.ctx, ENG_AUDIO_T_CTX);
    if (!ctx_slot) {
        set_error(ENG_AUDIO_STATUS_INVALID_HANDLE);
        return 0;
    }
    IPLProbeArray array = NULL;
    if (iplProbeArrayCreate(ctx_slot->obj.ctx.ctx, &array)
            != IPL_STATUS_SUCCESS || array == NULL) {
        set_error(ENG_AUDIO_STATUS_INIT_FAILED);
        return 0;
    }
    // Uniform-floor grid over the AABB: phonon's generation params map
    // the unit cube [0,1]^3 through a row-major transform (phonon.h:
    // "elements, in row-major order") — per-axis scale (max - min),
    // translate min. The probe radius is phonon's internal rule (the
    // grid spacing), not ours.
    IPLProbeGenerationParams gp;
    memset(&gp, 0, sizeof(gp));
    gp.type = IPL_PROBEGENERATIONTYPE_UNIFORMFLOOR;
    gp.spacing = spacing;
    gp.height = height;
    for (int32_t axis = 0; axis < 3; axis++) {
        gp.transform.elements[axis][axis] =
            bounds_max.data[axis] - bounds_min.data[axis];
        gp.transform.elements[axis][3] = bounds_min.data[axis];
    }
    gp.transform.elements[3][3] = 1.0f;
    iplProbeArrayGenerateProbes(array, scene_slot->obj.scene, &gp);
    const int32_t num = iplProbeArrayGetNumProbes(array);
    if (num <= 0) {
        // A valid AABB with spacing > 0 should always yield a grid; an
        // empty one leaves nothing to bake — refuse rather than hand
        // back a batch that can't bake.
        iplProbeArrayRelease(&array);
        set_error(ENG_AUDIO_STATUS_INIT_FAILED);
        return 0;
    }
    iplProbeBatchAddProbeArray(s->obj.batch.batch, array);
    iplProbeArrayRelease(&array);
    set_error(ENG_AUDIO_STATUS_OK);
    return (uint64_t)num;
}

// --- Bake orchestration (M9-T5 c3) ------------------------------------------------

// The engine's variation constants mirror phonon's enum order
// (REVERB/STATICSOURCE/STATICLISTENER/DYNAMIC); the table keeps the
// mapping explicit rather than relying on the match.
static const IPLBakedDataVariation kBakeVariation[4] = {
    IPL_BAKEDDATAVARIATION_REVERB,
    IPL_BAKEDDATAVARIATION_STATICSOURCE,
    IPL_BAKEDDATAVARIATION_STATICLISTENER,
    IPL_BAKEDDATAVARIATION_DYNAMIC,
};

// Progress sink (M9-T5 c3): phonon's baker callback writes the batch's
// progress field. 4.8.1's bakers block the caller's thread, so the
// poller is normally another thread or a post-return read; the plain
// float write is the engine's single-caller contract's territory
// (ADR-15 §2). IPLCALL matches the callback typedef's calling
// convention (empty on this platform's ABI, __stdcall on x86 Windows).
static void IPLCALL eng_audio_bake_progress_sink(IPLfloat32 progress,
                                                 void* userData)
{
    ((BatchObj*)userData)->bake_progress = progress;
}

// Bake one reflections layer (synchronous; see the header for the
// refuse-not-clamp ranges). Shared body for both bakers' post-call
// verification: phonon's bake calls return void, so a phonon-side
// rejection surfaces only through the log sink — the layer's data size
// is the shim's evidence that something came out.
static uint64_t bake_verify(uint64_t batch_handle,
                            const IPLBakedDataIdentifier* identifier)
{
    Slot* s = slot_get(batch_handle, ENG_AUDIO_T_BATCH);
    if (iplProbeBatchGetDataSize(s->obj.batch.batch,
                                 (IPLBakedDataIdentifier*)identifier) <= 0) {
        s->obj.batch.bake_progress = 0.0f;
        set_error(ENG_AUDIO_STATUS_INIT_FAILED);
        return ENG_AUDIO_STATUS_INIT_FAILED;
    }
    s->obj.batch.bake_progress = 1.0f;  // pin the finish (the callback's
                                        // last value is 1.0 in 4.8.1; the
                                        // pin keeps the contract ours)
    set_error(ENG_AUDIO_STATUS_OK);
    return ENG_AUDIO_STATUS_OK;
}

uint64_t eng_audio_bake_reflections(uint64_t batch_handle, uint64_t scene_handle,
                                    const eng_audio_reflections_bake_params *params)
{
    Slot* s = slot_get(batch_handle, ENG_AUDIO_T_BATCH);
    Slot* scene_slot = slot_get(scene_handle, ENG_AUDIO_T_SCENE);
    if (!s || !scene_slot) {
        set_error(ENG_AUDIO_STATUS_INVALID_HANDLE);
        return ENG_AUDIO_STATUS_INVALID_HANDLE;
    }
    eng_audio_reflections_bake_params p;
    if (params != NULL) {
        p = *params;
    } else {
        eng_audio_reflections_bake_params_init(&p);
    }
    // Refuse-not-clamp (the sim_create_ex shape; the !(x > y) form
    // rejects NaN too). variation: REVERB/STATICSOURCE/STATICLISTENER —
    // DYNAMIC is probe-pair data, meaningless for reflections.
    if (!(p.simulated_duration > 0.0f) || !(p.saved_duration > 0.0f)
            || p.saved_duration > p.simulated_duration
            || !(p.irradiance_min_distance >= 0.0f)
            || p.order < 0 || p.order > 4
            || p.num_rays < 1 || p.num_diffuse_samples < 0
            || p.num_bounces < 0 || p.ray_batch_size < 1
            || p.bake_batch_size < 1 || p.num_threads < 0
            || p.variation < ENG_AUDIO_BAKE_VARIATION_REVERB
            || p.variation > ENG_AUDIO_BAKE_VARIATION_STATICLISTENER
            || p.bake_flags == 0 || (p.bake_flags & ~ENG_AUDIO_BAKE_FLAGS_ALL)
            || (p.variation != ENG_AUDIO_BAKE_VARIATION_REVERB
                && !(p.endpoint[3] > 0.0f))) {
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return ENG_AUDIO_STATUS_INVALID_ARG;
    }
    Slot* ctx_slot = slot_get(s->obj.batch.ctx, ENG_AUDIO_T_CTX);
    if (!ctx_slot) {
        set_error(ENG_AUDIO_STATUS_INVALID_HANDLE);
        return ENG_AUDIO_STATUS_INVALID_HANDLE;
    }
    IPLReflectionsBakeParams rp;
    memset(&rp, 0, sizeof(rp));
    rp.scene = scene_slot->obj.scene;
    rp.probeBatch = s->obj.batch.batch;
    rp.sceneType = IPL_SCENETYPE_DEFAULT;  // the shim's scenes are all DEFAULT
    rp.identifier.type = IPL_BAKEDDATATYPE_REFLECTIONS;
    rp.identifier.variation = kBakeVariation[p.variation];
    if (p.variation != ENG_AUDIO_BAKE_VARIATION_REVERB) {
        rp.identifier.endpointInfluence.center.x = p.endpoint[0];
        rp.identifier.endpointInfluence.center.y = p.endpoint[1];
        rp.identifier.endpointInfluence.center.z = p.endpoint[2];
        rp.identifier.endpointInfluence.radius = p.endpoint[3];
    }
    rp.bakeFlags = (IPLReflectionsBakeFlags)p.bake_flags;
    rp.numRays = p.num_rays;
    rp.numDiffuseSamples = p.num_diffuse_samples;
    rp.numBounces = p.num_bounces;
    rp.simulatedDuration = p.simulated_duration;
    rp.savedDuration = p.saved_duration;
    rp.order = p.order;
    rp.numThreads = p.num_threads > 0 ? p.num_threads : 1;  // 0 = deterministic default
    rp.irradianceMinDistance = p.irradiance_min_distance;
    rp.bakeBatchSize = p.bake_batch_size;
    rp.rayBatchSize = p.ray_batch_size;
    s->obj.batch.bake_progress = 0.0f;
    iplReflectionsBakerBake(ctx_slot->obj.ctx.ctx, &rp,
                            eng_audio_bake_progress_sink, &s->obj.batch);
    return bake_verify(batch_handle, &rp.identifier);
}

uint64_t eng_audio_bake_pathing(uint64_t batch_handle, uint64_t scene_handle,
                                const eng_audio_path_bake_params *params)
{
    Slot* s = slot_get(batch_handle, ENG_AUDIO_T_BATCH);
    Slot* scene_slot = slot_get(scene_handle, ENG_AUDIO_T_SCENE);
    if (!s || !scene_slot) {
        set_error(ENG_AUDIO_STATUS_INVALID_HANDLE);
        return ENG_AUDIO_STATUS_INVALID_HANDLE;
    }
    eng_audio_path_bake_params p;
    if (params != NULL) {
        p = *params;
    } else {
        eng_audio_path_bake_params_init(&p);
    }
    // Refuse-not-clamp: radius > 0, threshold in [0, 1], ranges > 0,
    // samples >= 1, threads >= 0. The variation is fixed (DYNAMIC —
    // probe pairs), not a param.
    if (!(p.radius > 0.0f) || !(p.threshold >= 0.0f) || !(p.threshold <= 1.0f)
            || !(p.vis_range > 0.0f) || !(p.path_range > 0.0f)
            || p.num_samples < 1 || p.num_threads < 0) {
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return ENG_AUDIO_STATUS_INVALID_ARG;
    }
    Slot* ctx_slot = slot_get(s->obj.batch.ctx, ENG_AUDIO_T_CTX);
    if (!ctx_slot) {
        set_error(ENG_AUDIO_STATUS_INVALID_HANDLE);
        return ENG_AUDIO_STATUS_INVALID_HANDLE;
    }
    IPLPathBakeParams pp;
    memset(&pp, 0, sizeof(pp));
    pp.scene = scene_slot->obj.scene;
    pp.probeBatch = s->obj.batch.batch;
    pp.identifier.type = IPL_BAKEDDATATYPE_PATHING;
    pp.identifier.variation = IPL_BAKEDDATAVARIATION_DYNAMIC;
    pp.numSamples = p.num_samples;
    pp.radius = p.radius;
    pp.threshold = p.threshold;
    pp.visRange = p.vis_range;
    pp.pathRange = p.path_range;
    pp.numThreads = p.num_threads > 0 ? p.num_threads : 1;
    s->obj.batch.bake_progress = 0.0f;
    iplPathBakerBake(ctx_slot->obj.ctx.ctx, &pp,
                     eng_audio_bake_progress_sink, &s->obj.batch);
    return bake_verify(batch_handle, &pp.identifier);
}

float eng_audio_bake_progress(uint64_t batch_handle)
{
    Slot* s = slot_get(batch_handle, ENG_AUDIO_T_BATCH);
    if (!s) {
        set_error(ENG_AUDIO_STATUS_INVALID_HANDLE);
        return 0.0f;
    }
    set_error(ENG_AUDIO_STATUS_OK);
    return s->obj.batch.bake_progress;
}

uint64_t eng_audio_bake_cancel(uint64_t ctx_handle)
{
    Slot* ctx_slot = slot_get(ctx_handle, ENG_AUDIO_T_CTX);
    if (!ctx_slot) {
        set_error(ENG_AUDIO_STATUS_INVALID_HANDLE);
        return ENG_AUDIO_STATUS_INVALID_HANDLE;
    }
    // Both data types: the engine bakes one layer at a time per context,
    // so whichever bake is running is the one that responds. An idle
    // context is a benign no-op (verified headlessly — M9-T5 c3 probe).
    iplReflectionsBakerCancelBake(ctx_slot->obj.ctx.ctx);
    iplPathBakerCancelBake(ctx_slot->obj.ctx.ctx);
    set_error(ENG_AUDIO_STATUS_OK);
    return ENG_AUDIO_STATUS_OK;
}

uint64_t eng_audio_bake_save(uint64_t batch_handle, EngU8Slice out)
{
    // The zero-hash convenience (the sim_create/_ex shape): no stale-
    // detection hashes — c4's bake commands use the _ex form.
    return eng_audio_bake_save_ex(batch_handle, 0, 0, 0, out);
}

uint64_t eng_audio_bake_save_ex(uint64_t batch_handle, uint64_t hash_scene,
                                uint64_t hash_material, uint64_t hash_settings,
                                EngU8Slice out)
{
    Slot* s = slot_get(batch_handle, ENG_AUDIO_T_BATCH);
    if (!s) {
        set_error(ENG_AUDIO_STATUS_INVALID_HANDLE);
        return 0;
    }
    Slot* ctx_slot = slot_get(s->obj.batch.ctx, ENG_AUDIO_T_CTX);
    if (!ctx_slot) {
        set_error(ENG_AUDIO_STATUS_INVALID_HANDLE);
        return 0;
    }
    // Serialize into an empty serialized object (phonon allocates — the
    // guide's scene-serialization pattern), then wrap in the engine's
    // versioned container: header + hash block + phonon payload.
    IPLSerializedObjectSettings so_settings;
    memset(&so_settings, 0, sizeof(so_settings));
    so_settings.data = NULL;
    so_settings.size = 0;
    IPLSerializedObject so = NULL;
    if (iplSerializedObjectCreate(ctx_slot->obj.ctx.ctx, &so_settings, &so)
            != IPL_STATUS_SUCCESS || so == NULL) {
        set_error(ENG_AUDIO_STATUS_INIT_FAILED);
        return 0;
    }
    iplProbeBatchSave(s->obj.batch.batch, so);
    const IPLsize payload = iplSerializedObjectGetSize(so);
    const IPLbyte* data = iplSerializedObjectGetData(so);
    const uint64_t total = (uint64_t)sizeof(EngAudioBakeHeader)
                         + ENG_AUDIO_BAKE_HASH_BLOCK_SIZE + payload;
    if (payload == 0 || data == NULL || out.len < (int64_t)total) {
        iplSerializedObjectRelease(&so);
        set_error(payload == 0 ? ENG_AUDIO_STATUS_INIT_FAILED
                               : ENG_AUDIO_STATUS_BUFFER_TOO_SMALL);
        return 0;
    }
    const uint64_t hashes[3] = { hash_scene, hash_material, hash_settings };
    EngAudioBakeHeader header;
    memset(&header, 0, sizeof(header));
    header.magic = ENG_AUDIO_BAKE_MAGIC;
    header.format_version = ENG_AUDIO_BAKE_VERSION;
    header.phonon_version = (uint32_t)STEAMAUDIO_VERSION;
    header.has_hash_block = 1;
    header.payload_size = ENG_AUDIO_BAKE_HASH_BLOCK_SIZE + payload;
    memcpy(out.data, &header, sizeof(header));
    memcpy(out.data + sizeof(header), hashes, sizeof(hashes));
    memcpy(out.data + sizeof(header) + ENG_AUDIO_BAKE_HASH_BLOCK_SIZE,
           data, payload);
    iplSerializedObjectRelease(&so);
    set_error(ENG_AUDIO_STATUS_OK);
    return total;
}

uint64_t eng_audio_bake_load(uint64_t ctx_handle, EngU8ConstSlice data_in)
{
    Slot* ctx_slot = slot_get(ctx_handle, ENG_AUDIO_T_CTX);
    if (!ctx_slot) {
        set_error(ENG_AUDIO_STATUS_INVALID_HANDLE);
        return 0;
    }
    const uint8_t* buf = data_in.data;
    const int64_t buf_len = data_in.len;
    if (!buf || buf_len < (int64_t)sizeof(EngAudioBakeHeader)) {
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return 0;
    }
    EngAudioBakeHeader header;
    memcpy(&header, buf, sizeof(header));
    // The version gate (R-AUDIO-7's "versioned, relocatable data"):
    // magic, container format, and phonon version must ALL match, or the
    // blob is rejected — never misread. v1 blobs (no hash block) fall to
    // the format gate: VERSION_MISMATCH forces the re-bake, by design.
    if (header.magic != ENG_AUDIO_BAKE_MAGIC) {
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return 0;
    }
    if (header.format_version != ENG_AUDIO_BAKE_VERSION
        || header.phonon_version != (uint32_t)STEAMAUDIO_VERSION) {
        set_error(ENG_AUDIO_STATUS_VERSION_MISMATCH);
        return 0;
    }
    if (header.has_hash_block != 1) {
        // A v2 header claiming no block is malformed (v1's reserved
        // field sits here — v1 never reaches this check).
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return 0;
    }
    // payload_size counts the hash block + the phonon payload; the block
    // must fit, and so must a non-empty phonon payload (save refuses
    // empty payloads, so a valid blob always has one).
    if (header.payload_size <= ENG_AUDIO_BAKE_HASH_BLOCK_SIZE
        || header.payload_size
               > (uint64_t)(buf_len - (int64_t)sizeof(EngAudioBakeHeader))) {
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);
        return 0;
    }
    const uint8_t* payload = buf + sizeof(EngAudioBakeHeader)
                                   + ENG_AUDIO_BAKE_HASH_BLOCK_SIZE;
    const uint64_t payload_len =
        header.payload_size - ENG_AUDIO_BAKE_HASH_BLOCK_SIZE;
    uint64_t hashes[3];
    memcpy(hashes, buf + sizeof(EngAudioBakeHeader), sizeof(hashes));
    IPLSerializedObjectSettings so_settings;
    memset(&so_settings, 0, sizeof(so_settings));
    so_settings.data = (IPLbyte*)payload;
    so_settings.size = (IPLsize)payload_len;
    IPLSerializedObject so = NULL;
    if (iplSerializedObjectCreate(ctx_slot->obj.ctx.ctx, &so_settings, &so)
            != IPL_STATUS_SUCCESS || so == NULL) {
        set_error(ENG_AUDIO_STATUS_INIT_FAILED);
        return 0;
    }
    const uint64_t handle = slot_alloc(ENG_AUDIO_T_BATCH);
    if (handle == 0) {
        iplSerializedObjectRelease(&so);
        return 0;
    }
    IPLProbeBatch batch = NULL;
    if (iplProbeBatchLoad(ctx_slot->obj.ctx.ctx, so, &batch)
            != IPL_STATUS_SUCCESS || batch == NULL) {
        iplSerializedObjectRelease(&so);
        memset(slot_get(handle, ENG_AUDIO_T_BATCH), 0, sizeof(Slot));
        set_error(ENG_AUDIO_STATUS_INVALID_ARG);  // corrupt payload
        return 0;
    }
    // Commit the loaded batch before handing it out (phonon 4.8.1
    // requirement, characterized by the c5 spike probe): a batch from
    // iplProbeBatchLoad carries an unfinalized internal state — attached
    // to a simulator WITHOUT this commit, iplSimulatorRunReflections
    // segfaults. A freshly built batch is committed by the caller's own
    // probe_add/commit sequence, so only the load path needs this.
    iplProbeBatchCommit(batch);
    iplSerializedObjectRelease(&so);
    slot_get(handle, ENG_AUDIO_T_BATCH)->obj.batch.batch = batch;
    slot_get(handle, ENG_AUDIO_T_BATCH)->obj.batch.ctx = ctx_handle;
    memcpy(slot_get(handle, ENG_AUDIO_T_BATCH)->obj.batch.hashes, hashes,
           sizeof(hashes));
    set_error(ENG_AUDIO_STATUS_OK);
    return handle;
}

void eng_audio_bake_get_hashes(uint64_t batch_handle, uint64_t* out_scene,
                               uint64_t* out_material, uint64_t* out_settings)
{
    Slot* s = slot_get(batch_handle, ENG_AUDIO_T_BATCH);
    // Zero-fill when the batch was not loaded from a container (created
    // batches carry zeros — slot_alloc memsets), or a hash was not
    // provided (FNV-1a never yields 0 over real data).
    uint64_t hashes[3] = { 0, 0, 0 };
    if (s)
        memcpy(hashes, s->obj.batch.hashes, sizeof(hashes));
    if (out_scene)
        *out_scene = hashes[0];
    if (out_material)
        *out_material = hashes[1];
    if (out_settings)
        *out_settings = hashes[2];
    set_error(s ? ENG_AUDIO_STATUS_OK : ENG_AUDIO_STATUS_INVALID_HANDLE);
}

void eng_audio_sim_add_baked(uint64_t sim_handle, uint64_t batch_handle)
{
    Slot* sim_slot = slot_get(sim_handle, ENG_AUDIO_T_SIM);
    Slot* batch_slot = slot_get(batch_handle, ENG_AUDIO_T_BATCH);
    if (!sim_slot || !batch_slot)
        return;
    iplSimulatorAddProbeBatch(sim_slot->obj.sim.sim, batch_slot->obj.batch.batch);
    iplSimulatorCommit(sim_slot->obj.sim.sim);
    set_error(ENG_AUDIO_STATUS_OK);
}

#else  // !ENGINE_HAS_PHONON — the explicit fallback (R-AUDIO-13) -------------------------

uint64_t eng_audio_backend(void)
{
    return ENG_AUDIO_BACKEND_FALLBACK;
}

uint64_t eng_audio_version(void)
{
    return 0;
}

uint64_t eng_audio_init(int32_t sampling_rate, int32_t frame_size)
{
    (void)sampling_rate; (void)frame_size;
    set_error(ENG_AUDIO_STATUS_NO_BACKEND);
    return 0;
}

void eng_audio_shutdown(uint64_t ctx) { (void)ctx; }

uint64_t eng_audio_scene_create(uint64_t ctx)
{
    (void)ctx;
    set_error(ENG_AUDIO_STATUS_NO_BACKEND);
    return 0;
}

uint64_t eng_audio_mesh_add(uint64_t scene, EngF32Slice verts,
                            EngI32Slice tris, EngF32Slice materials,
                            EngI32Slice mat_indices)
{
    (void)scene; (void)verts; (void)tris; (void)materials; (void)mat_indices;
    set_error(ENG_AUDIO_STATUS_NO_BACKEND);
    return 0;
}

void eng_audio_scene_commit(uint64_t scene) { (void)scene; }

void eng_audio_scene_destroy(uint64_t scene) { (void)scene; }

// M9-T4 c4: meshes never exist without a backend (mesh_add refuses),
// so the release has nothing to do — the destroy-family no-op.
void eng_audio_mesh_release(uint64_t mesh) { (void)mesh; }

uint64_t eng_audio_sim_create(uint64_t ctx, uint64_t scene, int32_t num_threads)
{
    (void)ctx; (void)scene; (void)num_threads;
    set_error(ENG_AUDIO_STATUS_NO_BACKEND);
    return 0;
}

uint64_t eng_audio_sim_create_ex(uint64_t ctx, uint64_t scene,
                                 int32_t num_threads,
                                 const eng_audio_sim_params *params)
{
    (void)ctx; (void)scene; (void)num_threads; (void)params;
    set_error(ENG_AUDIO_STATUS_NO_BACKEND);
    return 0;
}

uint64_t eng_audio_source_create(uint64_t sim)
{
    (void)sim;
    set_error(ENG_AUDIO_STATUS_NO_BACKEND);
    return 0;
}

void eng_audio_source_destroy(uint64_t sim, uint64_t src)
{
    (void)sim; (void)src;
}

void eng_audio_sim_set_listener(uint64_t sim, EngF32Slice right,
                                EngF32Slice up, EngF32Slice ahead,
                                EngF32Slice pos)
{
    (void)sim; (void)right; (void)up; (void)ahead; (void)pos;
}

void eng_audio_source_set(uint64_t sim, uint64_t src, EngF32Slice pos)
{
    (void)sim; (void)src; (void)pos;
}

void eng_audio_sim_commit(uint64_t sim) { (void)sim; }

void eng_audio_sim_run_direct(uint64_t sim) { (void)sim; }

void eng_audio_sim_run_reflections(uint64_t sim) { (void)sim; }

void eng_audio_source_get_direct(uint64_t sim, uint64_t src,
                                 EngAudioDirectOutputs* out)
{
    (void)sim; (void)src;
    if (out)
        memset(out, 0, sizeof(*out));
    set_error(ENG_AUDIO_STATUS_NO_BACKEND);
}

void eng_audio_source_get_reflections(uint64_t sim, uint64_t src,
                                      EngAudioReflectionOutputs* out)
{
    (void)sim; (void)src;
    if (out)
        memset(out, 0, sizeof(*out));
    set_error(ENG_AUDIO_STATUS_NO_BACKEND);
}

uint64_t eng_audio_effects_create(uint64_t ctx, int32_t sr, int32_t fs)
{
    (void)ctx; (void)sr; (void)fs;
    set_error(ENG_AUDIO_STATUS_NO_BACKEND);
    return 0;
}

void eng_audio_effects_destroy(uint64_t effects) { (void)effects; }

uint64_t eng_audio_render_direct(uint64_t effects,
                                 float distance_attenuation,
                                 EngF32Slice air_absorption,
                                 float directivity, float occlusion,
                                 uint32_t flags,
                                 EngF32Slice in, EngF32SliceMut out)
{
    (void)effects; (void)distance_attenuation; (void)air_absorption;
    (void)directivity; (void)occlusion; (void)flags; (void)in; (void)out;
    set_error(ENG_AUDIO_STATUS_NO_BACKEND);
    return ENG_AUDIO_STATUS_NO_BACKEND;
}

uint64_t eng_audio_render_stereo(uint64_t effects, EngF32Slice direction,
                                 float spatial_blend,
                                 EngF32Slice in, EngF32SliceMut out)
{
    (void)effects; (void)direction; (void)spatial_blend; (void)in; (void)out;
    set_error(ENG_AUDIO_STATUS_NO_BACKEND);
    return ENG_AUDIO_STATUS_NO_BACKEND;
}

uint64_t eng_audio_render_binaural(uint64_t effects, EngF32Slice direction,
                                   float spatial_blend,
                                   EngF32Slice in, EngF32SliceMut out)
{
    (void)effects; (void)direction; (void)spatial_blend; (void)in; (void)out;
    set_error(ENG_AUDIO_STATUS_NO_BACKEND);
    return ENG_AUDIO_STATUS_NO_BACKEND;
}

// M9-T3 c3: the per-source binaural surface also has no backend —
// eng_audio_backend() == FALLBACK, so the device shim never attaches a
// phonon spatializer and eng_spatial falls back to engine pan (R-AUDIO-4).
uint64_t eng_audio_hrtf_create(uint64_t ctx, int32_t sr, int32_t fs)
{
    (void)ctx; (void)sr; (void)fs;
    set_error(ENG_AUDIO_STATUS_NO_BACKEND);
    return 0;
}

void eng_audio_hrtf_destroy(uint64_t hrtf) { (void)hrtf; }

uint64_t eng_audio_binaural_create(uint64_t ctx, int32_t sr, int32_t fs,
                                   uint64_t hrtf)
{
    (void)ctx; (void)sr; (void)fs; (void)hrtf;
    set_error(ENG_AUDIO_STATUS_NO_BACKEND);
    return 0;
}

void eng_audio_binaural_destroy(uint64_t fx) { (void)fx; }

void eng_audio_binaural_reset(uint64_t fx) { (void)fx; }

uint64_t eng_audio_binaural_render(uint64_t fx, EngF32Slice direction,
                                   float spatial_blend,
                                   EngF32Slice in, EngF32SliceMut out)
{
    (void)fx; (void)direction; (void)spatial_blend; (void)in; (void)out;
    set_error(ENG_AUDIO_STATUS_NO_BACKEND);
    return ENG_AUDIO_STATUS_NO_BACKEND;
}

uint64_t eng_audio_reverb_create(uint64_t ctx, int32_t sr, int32_t fs,
                                 float duration, int32_t order)
{
    (void)ctx; (void)sr; (void)fs; (void)duration; (void)order;
    set_error(ENG_AUDIO_STATUS_NO_BACKEND);
    return 0;
}

void eng_audio_reverb_destroy(uint64_t reverb) { (void)reverb; }

uint64_t eng_audio_reverb_render(uint64_t reverb, uint64_t sim, uint64_t src,
                                 EngF32Slice in, EngF32SliceMut out)
{
    (void)reverb; (void)sim; (void)src; (void)in; (void)out;
    set_error(ENG_AUDIO_STATUS_NO_BACKEND);
    return ENG_AUDIO_STATUS_NO_BACKEND;
}

uint64_t eng_audio_reverb_decode(uint64_t reverb, EngF32Slice in_amb,
                                 EngF32SliceMut out)
{
    (void)reverb; (void)in_amb; (void)out;
    set_error(ENG_AUDIO_STATUS_NO_BACKEND);
    return ENG_AUDIO_STATUS_NO_BACKEND;
}

uint64_t eng_audio_reverb_decode_ex(uint64_t reverb, EngF32Slice in_amb,
                                    EngF32SliceMut out, EngF32Slice orientation)
{
    (void)reverb; (void)in_amb; (void)out; (void)orientation;
    set_error(ENG_AUDIO_STATUS_NO_BACKEND);
    return ENG_AUDIO_STATUS_NO_BACKEND;
}

int32_t eng_audio_ambisonic_convert(uint64_t ctx, int32_t format_in,
                                    int32_t format_out, int32_t num_channels,
                                    EngF32Slice in, EngF32SliceMut out)
{
    (void)ctx; (void)format_in; (void)format_out; (void)num_channels;
    (void)in; (void)out;
    set_error(ENG_AUDIO_STATUS_NO_BACKEND);
    return ENG_AUDIO_STATUS_NO_BACKEND;
}

uint64_t eng_audio_probe_batch_create(uint64_t ctx)
{
    (void)ctx;
    set_error(ENG_AUDIO_STATUS_NO_BACKEND);
    return 0;
}

void eng_audio_probe_batch_add_probe(uint64_t batch, EngF32Slice center,
                                     float radius)
{
    (void)batch; (void)center; (void)radius;
}

void eng_audio_probe_batch_commit(uint64_t batch) { (void)batch; }

uint64_t eng_audio_probe_batch_num_probes(uint64_t batch)
{
    (void)batch;
    set_error(ENG_AUDIO_STATUS_NO_BACKEND);
    return 0;
}

void eng_audio_probe_batch_destroy(uint64_t batch) { (void)batch; }

uint64_t eng_audio_bake_save(uint64_t batch, EngU8Slice out)
{
    (void)batch; (void)out;
    set_error(ENG_AUDIO_STATUS_NO_BACKEND);
    return 0;
}

uint64_t eng_audio_bake_save_ex(uint64_t batch, uint64_t hash_scene,
                                uint64_t hash_material, uint64_t hash_settings,
                                EngU8Slice out)
{
    (void)batch; (void)hash_scene; (void)hash_material; (void)hash_settings;
    (void)out;
    set_error(ENG_AUDIO_STATUS_NO_BACKEND);
    return 0;
}

uint64_t eng_audio_bake_load(uint64_t ctx, EngU8ConstSlice data)
{
    (void)ctx; (void)data;
    set_error(ENG_AUDIO_STATUS_NO_BACKEND);
    return 0;
}

// Bake orchestration degrades explicitly too (M9-T5 c3).
uint64_t eng_audio_probe_batch_generate(uint64_t batch, uint64_t scene,
                                        EngF32Slice bounds_min,
                                        EngF32Slice bounds_max,
                                        float spacing, float height)
{
    (void)batch; (void)scene; (void)bounds_min; (void)bounds_max;
    (void)spacing; (void)height;
    set_error(ENG_AUDIO_STATUS_NO_BACKEND);
    return 0;
}

uint64_t eng_audio_bake_reflections(uint64_t batch, uint64_t scene,
                                    const eng_audio_reflections_bake_params *params)
{
    (void)batch; (void)scene; (void)params;
    set_error(ENG_AUDIO_STATUS_NO_BACKEND);
    return ENG_AUDIO_STATUS_NO_BACKEND;
}

uint64_t eng_audio_bake_pathing(uint64_t batch, uint64_t scene,
                                const eng_audio_path_bake_params *params)
{
    (void)batch; (void)scene; (void)params;
    set_error(ENG_AUDIO_STATUS_NO_BACKEND);
    return ENG_AUDIO_STATUS_NO_BACKEND;
}

float eng_audio_bake_progress(uint64_t batch)
{
    (void)batch;
    set_error(ENG_AUDIO_STATUS_NO_BACKEND);
    return 0.0f;
}

uint64_t eng_audio_bake_cancel(uint64_t ctx)
{
    (void)ctx;
    set_error(ENG_AUDIO_STATUS_NO_BACKEND);
    return ENG_AUDIO_STATUS_NO_BACKEND;
}

void eng_audio_bake_get_hashes(uint64_t batch, uint64_t* out_scene,
                               uint64_t* out_material, uint64_t* out_settings)
{
    (void)batch;
    if (out_scene)
        *out_scene = 0;
    if (out_material)
        *out_material = 0;
    if (out_settings)
        *out_settings = 0;
    set_error(ENG_AUDIO_STATUS_NO_BACKEND);
}

void eng_audio_sim_add_baked(uint64_t sim, uint64_t batch)
{
    (void)sim; (void)batch;
}

#endif  // ENGINE_HAS_PHONON
