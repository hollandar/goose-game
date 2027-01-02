// assets — asset registry (path → handle, refcount, content hash),
// glTF import, texture import & upload, material assets (.mat),
// watch/re-import.
// REQUIREMENTS R-ASSET-*; DESIGN.md §3/§11. M1-T2: texture import &
// upload — image decode (eng_assets: stb → RGBA8 + mip chains), GPU
// upload through eng_render's staging ring + fence (R-ASSET-3), sampler
// creation. M1-T3: glTF import (eng_gltf: vendored cgltf → flat
// descriptors, R-ASSET-1). M1-T4: the registry (path → refcounted
// handles, load-once + unload, R-ASSET-4). M1-T5: mesh GPU import —
// glTF primitives → interleaved vertex/index buffers through the
// staging ring (R-ASSET-3/5) + per-node scene draws (ADR-04).
// M1-T6: material assets — glTF metallic-roughness → Material (the
// reflection-driven std140 block render_bindings reflects from
// material.slang) + .mat sidecar I/O (R-ASSET-7, ADR-05). M1-T10:
// equirectangular → cubemap conversion (eng_image_cube_from_equirect)
// + cubemap GPU upload (cube_upload) for the IBL/sky cubemap paths
// (R-REN-4).
namespace assets;

import std;
import dictionary; // registry key/value table (DESIGN §11)
import os;         // read_file: content hashes (R-ASSET-4/6)
import engine;     // log facade: registry errors are logged (M1-T4)
import geometry;   // AABB: mesh-local bounds (M1-T5)
import mat;        // float4x4 world matrices (ADR-01, M1-T5)
import json;       // .mat sidecar parse (R-ASSET-7, M1-T6)
import render_bindings; // generated reflection tables: material block layout (M1-T6)

/// Module name, for import verification and diagnostics.
/// Example:
///     let n = assets::name();   // "assets"
fn name() -> u8[:] { "assets" }

// === CPU decode (eng_assets shim, M1-T2) ========================================
//
// stb_image (vendored, v2.34) behind 1-based u64 table handles: 0 =
// failure. Images and mip chains share one handle table (a chain's
// level 0 is a copy of the source). The sRGB distinction (R-ASSET-2) is
// not a decode step: stb hands back the file's encoded bytes either way;
// the flag travels to texture_upload(), which picks the SRGB vs UNORM
// VkFormat (hardware decodes SRGB on sample — albedo vs data maps).

extern fn eng_image_load(path: const u8[:]) -> u64 = "eng_image_load";
extern fn eng_image_load_mem(data: const u8[:]) -> u64 = "eng_image_load_mem";
extern fn eng_fs_mtime(path: const u8[:]) -> i64 = "eng_fs_mtime";
extern fn eng_fs_size(path: const u8[:]) -> i64 = "eng_fs_size";
extern fn eng_image_width(image: u64) -> i32 = "eng_image_width";
extern fn eng_image_height(image: u64) -> i32 = "eng_image_height";
extern fn eng_image_bytes(image: u64) -> i64 = "eng_image_bytes";
extern fn eng_image_copy(image: u64, out: u8[:]) -> i64 = "eng_image_copy";
extern fn eng_image_hash(image: u64) -> u64 = "eng_image_hash";
extern fn eng_image_destroy(image: u64) = "eng_image_destroy";
extern fn eng_image_gen_mips(image: u64) -> u64 = "eng_image_gen_mips";
extern fn eng_image_mip_count(mips: u64) -> i32 = "eng_image_mip_count";
extern fn eng_image_mip_width(mips: u64, level: i32) -> i32 = "eng_image_mip_width";
extern fn eng_image_mip_height(mips: u64, level: i32) -> i32 = "eng_image_mip_height";
extern fn eng_image_mip_bytes(mips: u64, level: i32) -> i64 = "eng_image_mip_bytes";
extern fn eng_image_mip_total(mips: u64) -> i64 = "eng_image_mip_total";
extern fn eng_image_mip_copy(mips: u64, level: i32, out: u8[:]) -> i64 = "eng_image_mip_copy";
extern fn eng_image_cube_chain_bytes(face_size: i32, mip_levels: i32) -> i64 = "eng_image_cube_chain_bytes";
extern fn eng_image_cube_from_equirect(image: u64, face_size: i32, mip_levels: i32, out: u8[:]) -> i32 = "eng_image_cube_from_equirect";

extern fn eng_last_error_into(out: u8[:]) -> i64 = "eng_last_error_into";

// The shim's last error message (physics error_into pattern: C copies up
// to the buffer's length, returns the full length).
/// The module's last error message (empty if none).
/// Example:
///     let e = assets::last_error();
fn last_error() -> u8[>..] {
    var text: u8[>..] = [];
    text.resize(256, 0);
    let n = eng_last_error_into(text);
    if n > 256 { text.resize(256, 0); }
    text.resize(if n < 256 { n } else { 256 }, 0);
    return text;
}

/// A decoded image (handle 0 = load failed; last_error() has the reason).
struct Image {
    handle: u64,
    width:  i32,
    height: i32,
}

/// A mip chain (handle 0 = generation failed): level 0 is a copy of the
/// source, each next level the 2x2 box-filter average (truncated).
struct Mips {
    handle: u64,
    count:  i32, // floor(log2(max(w, h))) + 1
    total:  i64, // bytes of the whole chain (levels concatenated)
}

/// Load an image file as RGBA8 (PNG/JPEG/... — whatever stb decodes).
/// Example:
///     var img = assets::image_load("textures/sky.png");
fn image_load(path: const u8[:]) -> Image {
    let h = eng_image_load(path);
    if h == 0 { return Image { 0, 0, 0 }; }
    return Image { h, eng_image_width(h), eng_image_height(h) };
}

/// Same from memory (embed_file data) — identical decode, so pixels and
/// hash match the path-loaded image for the same bytes.
/// Example:
///     var data: u8[>..] = [];
///     var img = assets::image_load_mem(data);
fn image_load_mem(data: const u8[:]) -> Image {
    let h = eng_image_load_mem(data);
    if h == 0 { return Image { 0, 0, 0 }; }
    return Image { h, eng_image_width(h), eng_image_height(h) };
}

/// The RGBA8 pixels (width*height*4 bytes; empty on a failed image).
/// Example:
///     var img = assets::image_load("textures/sky.png");
///     var px = assets::image_pixels(img);
fn image_pixels(img: Image) -> u8[>..] {
    var out: u8[>..] = [];
    if img.handle == 0 { return out; }
    out.resize(img.width * img.height * 4, 0);
    let n = eng_image_copy(img.handle, out);
    if n != out.len { out.resize(0, 0); }
    return out;
}

/// FNV-1a 64 hash over the RGBA8 bytes (deterministic: stb is vendored).
/// Example:
///     var img = assets::image_load("textures/sky.png");
///     let h = assets::image_hash(img);
fn image_hash(img: Image) -> u64 {
    if img.handle == 0 { return 0; }
    return eng_image_hash(img.handle);
}

/// Destroy an image — or a mip chain (they share the handle table).
/// Example:
///     var img = assets::image_load("textures/sky.png");
///     assets::image_destroy(img);
fn image_destroy(img: Image) {
    if img.handle != 0 { eng_image_destroy(img.handle); }
}

/// Build the full mip chain for `img` (box filter, edges clamp, division
/// truncates — see eng_assets.h). count == 1 for a 1x1 image.
/// Example:
///     var img = assets::image_load("textures/sky.png");
///     var mips = assets::image_mips(img);
fn image_mips(img: Image) -> Mips {
    if img.handle == 0 { return Mips { 0, 0, 0 }; }
    let h = eng_image_gen_mips(img.handle);
    if h == 0 { return Mips { 0, 0, 0 }; }
    return Mips { h, eng_image_mip_count(h), eng_image_mip_total(h) };
}

/// Destroy a Mips chain (image_mips) — frees the native texture.
/// Example:
///     var mips = assets::Mips { .. };
///     assets::mips_destroy(mips);
fn mips_destroy(m: Mips) {
    if m.handle != 0 { eng_image_destroy(m.handle); }
}

/// One level's RGBA8 bytes (empty on a failed chain/level).
/// Example:
///     var mips = assets::Mips { .. };
///     var lvl = assets::mip_copy(mips, 0);
fn mip_copy(m: Mips, level: i32) -> u8[>..] {
    var out: u8[>..] = [];
    if m.handle == 0 || level < 0 || level >= m.count { return out; }
    let nb = eng_image_mip_bytes(m.handle, level);
    if nb <= 0 { return out; }
    out.resize(nb, 0);
    let n = eng_image_mip_copy(m.handle, level, out);
    if n != nb { out.resize(0, 0); }
    return out;
}

// === GPU upload (eng_render texture API, M1-T2) =================================
//
// eng_render owns the VkImage + the staging-ring upload (R-ASSET-3);
// this module orchestrates decode → chain → upload. Uploads are async:
// texture_wait() blocks on the upload fence before sampling, reading
// back, or destroying. The device handle is the eng_vk u64 from
// render::init (the engine is single-device per process).

extern fn eng_render_texture_create(device: u64, width: i32, height: i32, srgb: i32, mip_levels: i32, chain: u8[:]) -> u64 = "eng_render_texture_create";
extern fn eng_render_texture_create_cube(device: u64, size: i32, srgb: i32, mip_levels: i32, chain: u8[:]) -> u64 = "eng_render_texture_create_cube";
extern fn eng_render_texture_wait(texture: u64) -> i32 = "eng_render_texture_wait";
extern fn eng_render_texture_fence_done(texture: u64) -> i32 = "eng_render_texture_fence_done";
extern fn eng_render_texture_readback(texture: u64, level: i32, out: u8[:]) -> i32 = "eng_render_texture_readback";
extern fn eng_render_texture_destroy(texture: u64) = "eng_render_texture_destroy";
extern fn eng_render_sampler_create(device: u64, min_filter: i32, mag_filter: i32, wrap_u: i32, wrap_v: i32, aniso: i32) -> u64 = "eng_render_sampler_create";
extern fn eng_render_sampler_aniso_max(device: u64) -> i32 = "eng_render_sampler_aniso_max";
extern fn eng_render_sampler_destroy(sampler: u64) = "eng_render_sampler_destroy";

/// Sampler filter constants (mirror eng_render.h's ENG_TEX_*).
const FILTER_NEAREST: i32 = 0;
const FILTER_LINEAR:  i32 = 1;
/// Sampler wrap-mode constants.
const WRAP_REPEAT:          i32 = 0;
const WRAP_MIRRORED_REPEAT: i32 = 1;
const WRAP_CLAMP_TO_EDGE:   i32 = 2;

/// An uploaded GPU texture (handle 0 = upload failed; last_error() has
/// the reason). Carries its geometry so readback can size itself. Wait
/// with texture_wait() before first use. is_cube: created via
/// cube_upload (M1-T10) — readback then returns 6 faces per level and
/// draw paths validate it against BIND_TEXTURE_CUBE slots.
struct Texture {
    handle:     u64,
    width:      i32,
    height:     i32,
    mip_levels: i32,
    is_cube:    i32,
}

/// Decode → (optional) mip chain → GPU upload. `srgb` picks the SRGB
/// VkFormat for albedo (hardware decodes on sample) vs UNORM for data
/// maps (R-ASSET-2); `want_mips` generates the full chain first. The
/// upload is submitted on the staging ring and returns without waiting —
/// call texture_wait() before sampling/reading back/destroying.
/// Example:
///     var d = render::init(false, "");
///     var img = assets::image_load("textures/sky.png");
///     var tex = assets::texture_upload(d.handle, img, false, false);
fn texture_upload(device: u64, img: Image, srgb: bool, want_mips: bool) -> Texture {
    if img.handle == 0 || img.width <= 0 || img.height <= 0 {
        return Texture { 0, 0, 0, 0, 0 };
    }
    var chain:  u8[>..] = [];
    var levels: i32     = 1;
    if want_mips {
        let m = image_mips(img);
        if m.handle == 0 { return Texture { 0, 0, 0, 0, 0 }; }
        levels = m.count;
        chain.resize(m.total, 0);
        var off: i64 = 0;
        var ok = true;
        for lv in 0..levels {
            let src = mip_copy(m, lv);
            if src.len == 0 { ok = false; break; }
            for i in 0..src.len { chain[off + i] = src[i]; }
            off += eng_image_mip_bytes(m.handle, lv);
        }
        mips_destroy(m);
        if !ok { return Texture { 0, 0, 0, 0, 0 }; }
    } else {
        let nb = (img.width * img.height * 4) as i64;
        chain.resize(nb, 0);
        if eng_image_copy(img.handle, chain) != nb {
            return Texture { 0, 0, 0, 0, 0 };
        }
    }
    return Texture {
        eng_render_texture_create(device, img.width, img.height,
                                  if srgb { 1 } else { 0 }, levels, chain),
        img.width, img.height, levels, 0,
    };
}

/// Upload raw RGBA8 pixels as a texture (no decode — the bytes are
/// already RGBA8, row-major, 4 bytes/texel, exactly one level): the
/// font atlas (M6-T1, imgui.goose) and the future render-target paths
/// (M6-T3) ride it; file images go through texture_upload. `srgb`
/// picks the SRGB VkFormat for albedo vs UNORM for data (R-ASSET-2 —
/// the ImGui font atlas is glyph coverage data: srgb = false). Same
/// contract as texture_upload: staging-ring upload, returns without
/// waiting — texture_wait() before sampling/reading back/destroying.
/// Handle 0 on failure (bad extents / short buffer / Vulkan error).
/// Example:
///     var d = render::init(false, "");
///     var w: i32 = 64;
///     var h: i32 = 64;
///     var pixels: u8[>..] = [];
///     var tex = assets::texture_upload_rgba(d.handle, w, h, pixels, false);
///     assets::texture_wait(tex);
fn texture_upload_rgba(device: u64, width: i32, height: i32,
                       pixels: u8[:], srgb: bool) -> Texture {
    if width <= 0 || height <= 0 {
        return Texture { 0, 0, 0, 0, 0 };
    }
    let nb = (width * height * 4) as i64;
    if pixels.len < nb {
        return Texture { 0, 0, 0, 0, 0 };
    }
    let h = eng_render_texture_create(device, width, height,
                                      if srgb { 1 } else { 0 }, 1, pixels);
    if h == 0 {
        return Texture { 0, 0, 0, 0, 0 };
    }
    return Texture { h, width, height, 1, 0 };
}

/// Total bytes of a cubemap chain: 6 faces x sum over levels of
/// (face >> level)^2 texels x 4 (RGBA8). 0 on invalid extents (face
/// <= 0, mip_levels < 1 or > 32) — cube_from_equirect's output size and
/// cube_upload's chain-length contract both derive from it.
/// Example:
///     let bytes = assets::cube_chain_bytes(256, 5);
fn cube_chain_bytes(face_size: i32, mip_levels: i32) -> i64 {
    return eng_image_cube_chain_bytes(face_size, mip_levels);
}

/// Convert an equirectangular environment image to a cubemap mip chain
/// (M1-T10, R-REN-4): `face_size`-square faces, `mip_levels` levels
/// (the full chain is floor(log2(face_size)) + 1), the engine's pinned
/// equirect convention (skybox.slang / sky.goose). The returned bytes
/// are exactly what cube_upload's chain must hold: levels concatenated
/// (level 0 first), the 6 faces of each level in Vulkan order
/// (+X, -X, +Y, -Y, +Z, -Z). Empty on failure (bad image/extent; the
/// reason lands in last_error()).
/// Example:
///     var img = assets::image_load("textures/sky.png");
///     var chain = assets::cube_from_equirect(img, 256, 5);
fn cube_from_equirect(img: Image, face_size: i32, mip_levels: i32) -> u8[>..] {
    var out: u8[>..] = [];
    if img.handle == 0 { return out; }
    let nb = eng_image_cube_chain_bytes(face_size, mip_levels);
    if nb <= 0 { return out; }
    out.resize(nb, 0);
    if eng_image_cube_from_equirect(img.handle, face_size, mip_levels, out) != 0 {
        out.resize(0, 0);
    }
    return out;
}

/// Upload a cubemap chain (cube_from_equirect's bytes, or any chain in
/// the same layout) as a GPU texture. `srgb` picks the format like
/// texture_upload's — environment radiance is LINEAR data (srgb false);
/// the sky's cubemap path passes whatever its equirect fixture uses so
/// both paths encode identically. The upload is async: texture_wait()
/// before sampling. Handle 0 = failure (last_error() has the reason).
/// Example:
///     var d = render::init(false, "");
///     var chain: u8[>..] = [];
///     var tex = assets::cube_upload(d.handle, chain, 256, 5, false);
fn cube_upload(device: u64, chain: u8[:], face_size: i32, mip_levels: i32,
               srgb: bool) -> Texture {
    if face_size <= 0 || mip_levels < 1 {
        return Texture { 0, 0, 0, 0, 0 };
    }
    let nb = eng_image_cube_chain_bytes(face_size, mip_levels);
    if nb <= 0 || chain.len != nb {
        return Texture { 0, 0, 0, 0, 0 };
    }
    return Texture {
        eng_render_texture_create_cube(device, face_size,
                                       if srgb { 1 } else { 0 },
                                       mip_levels, chain),
        face_size, face_size, mip_levels, 1,
    };
}

/// Block until the upload fence signals (idempotent). true = done.
/// Example:
///     var tex = assets::Texture { .. };
///     let ready = assets::texture_wait(tex);
fn texture_wait(tex: Texture) -> bool {
    if tex.handle == 0 { return false; }
    return eng_render_texture_wait(tex.handle) == 0;
}

/// Non-blocking: true once the upload has been waited (false while the
/// fence may still be pending; invalid handles report false).
/// Example:
///     var tex = assets::Texture { .. };
///     let done = assets::texture_fence_done(tex);
fn texture_fence_done(tex: Texture) -> bool {
    if tex.handle == 0 { return false; }
    return eng_render_texture_fence_done(tex.handle) == 1;
}

/// Copy one mip level (0 = full res) back to the host: the level's
/// w*h*4 bytes (6 faces' worth, Vulkan order, for a cubemap), empty on
/// failure (bad handle/level or a Vulkan error). Blocking one-shot path
/// — test/debug, not per-frame.
/// Example:
///     var tex = assets::Texture { .. };
///     var px = assets::texture_readback(tex, 0);
fn texture_readback(tex: Texture, level: i32) -> u8[>..] {
    var out: u8[>..] = [];
    if tex.handle == 0 || level < 0 || level >= tex.mip_levels {
        return out;
    }
    var lw = tex.width >> level;
    if lw < 1 { lw = 1; }
    var lh = tex.height >> level;
    if lh < 1 { lh = 1; }
    var faces = 1;
    if tex.is_cube != 0 { faces = 6; }
    let nb = lw * lh * 4 * faces;
    out.resize(nb, 0);
    if eng_render_texture_readback(tex.handle, level, out) != 0 {
        out.resize(0, 0);
    }
    return out;
}

/// Destroy the texture (waits a pending upload first); safe on 0.
/// Example:
///     var tex = assets::Texture { .. };
///     assets::texture_destroy(tex);
fn texture_destroy(tex: Texture) {
    if tex.handle != 0 { eng_render_texture_destroy(tex.handle); }
}

/// Create a sampler: filter/wrap from the constants above; aniso 1 =
/// off, > 1 = anisotropic up to that factor (sampler_aniso_max() gives
/// the device cap, 0 = unsupported). Handle 0 = failure.
/// Example:
///     var d = render::init(false, "");
///     var s = assets::sampler_create(d.handle, assets::FILTER_LINEAR,
///           assets::FILTER_LINEAR, assets::WRAP_REPEAT,
///           assets::WRAP_REPEAT, 1);
fn sampler_create(device: u64, min: i32, mag: i32, wrap_u: i32, wrap_v: i32, aniso: i32) -> u64 {
    return eng_render_sampler_create(device, min, mag, wrap_u, wrap_v, aniso);
}

/// The device's max anisotropy factor (0 = samplerAnisotropy off).
/// Example:
///     var d = render::init(false, "");
///     let cap = assets::sampler_aniso_max(d.handle);
fn sampler_aniso_max(device: u64) -> i32 {
    return eng_render_sampler_aniso_max(device);
}

/// Destroy a sampler (sampler_create); handle 0 is a no-op.
/// Example:
///     var d = render::init(false, "");
///     var s = assets::sampler_create(d.handle, 0, 0, 0, 0, 1);
///     assets::sampler_destroy(s);
fn sampler_destroy(sampler: u64) {
    if sampler != 0 { eng_render_sampler_destroy(sampler); }
}

// === Stepped batch loads + progress (R-ASSET-8, M8-T5) =======================
//
// The editor loads many assets and needs progress without the API
// taking a threading dependency (R-ASSET-8: "v1 may be synchronous";
// the async capability is the staging-ring + fence shape texture_upload
// already has — issue now, texture_wait later). A batch makes that
// shape explicit: begin records the work, each step processes ONE unit
// (CPU decode -> async upload issue -> the CPU image is released), and
// the editor polls progress() between steps — done/total advance
// monotonically within one operation. Results are identical to the
// per-item image_load + texture_upload calls: a batch is those
// primitives in a loop, nothing more (the equivalence test 218_asset_batch
// pins both halves).
//
//   var d = render::init(false, "");
//   let n = assets::batch_begin_paths(d.handle, ["a.png", "b.png"], false, true);
//   while assets::batch_step() { }
//   let texs = assets::batch_textures();   // wait each with texture_wait
//   assets::batch_finish();
//
// The begin entry points COPY the sources (path strings or encoded
// bytes) into the batch's own buffer — the caller's arrays need not
// outlive the call, and the batch's CPU footprint is flat: one copy of
// the sources plus the issued textures, nothing per step.
//
// The glTF scene loader (v1.1 follow-up, REQUIREMENTS §18) adopts the
// same stepped pattern for its embedded-image + mesh units.

/// A stepped batch load's progress (R-ASSET-8): the editor polls
/// progress() once per frame while stepping. `done` is monotonically
/// non-decreasing within one operation; `total` is fixed at begin;
/// `stage` is a BATCH_STAGE_* value (0 idle, 1 uploading — the only
/// active shape in v1; the field exists so a multi-phase operation can
/// report phases without changing this struct).
struct LoadProgress {
    active: bool,   // a batch is open (begin .. finish)
    stage:  i32,    // BATCH_STAGE_*
    done:   i64,    // units completed in this operation
    total:  i64,    // units in this operation (fixed at begin)
}

/// LoadProgress.stage values.
const BATCH_STAGE_IDLE:   i32 = 0;
const BATCH_STAGE_UPLOAD: i32 = 1;

var g_batch_mem:    bool       = false;  // true = decode from bytes, not paths
var g_batch_dev:    u64        = 0;
var g_batch_srgb:   bool       = false;
var g_batch_mips:   bool       = false;
var g_batch_data:   u8[>..]    = [];    // the copied sources, concatenated
var g_batch_off:    i64[>..]   = [];    // unit i's start offset in g_batch_data
var g_batch_len:    i64[>..]   = [];    // unit i's byte length
var g_batch_next:   i64        = 0;
var g_batch_texs:   Texture[>..] = [];  // upload results, index-aligned
var g_batch_active: bool       = false;
var g_batch_done:   i64        = 0;
var g_batch_total:  i64        = 0;

// private: the step engine's shared teardown — the copied sources go (the final done/total stay for one last poll until the next begin).
fn batch_close() {
    g_batch_data = [];
    g_batch_off = [];
    g_batch_len = [];
    g_batch_texs = [];
    g_batch_next = 0;
    g_batch_active = false;
}

// private: copy one source slice into the batch buffer, recording its offset/length.
fn batch_add_source(src: const u8[:]) {
    let off = g_batch_data.len;
    var i = 0;
    while i < src.len {
        g_batch_data.push(src[i]);
        i = i + 1;
    }
    g_batch_off.push(off);
    g_batch_len.push(src.len);
}

/// Open a batch over file paths: each unit decodes its path (stb, the
/// exact image_load decode) and issues its upload (the exact
/// texture_upload async shape). device 0 = decode-only: every unit's
/// texture comes back handle 0, exactly like texture_upload(0, ...).
/// Returns the unit count (paths.len). Replaces any open batch; the
/// path strings are copied, so the caller's array need not outlive the
/// call.
/// Example:
///     let n = assets::batch_begin_paths(0, ["textures/a.png"], true, true);
fn batch_begin_paths(device: u64, paths: const (const u8[:])[:],
                     srgb: bool, want_mips: bool) -> i32 {
    batch_close();
    g_batch_mem = false;
    g_batch_dev = device;
    g_batch_srgb = srgb;
    g_batch_mips = want_mips;
    g_batch_done = 0;
    var i = 0;
    while i < paths.len {
        batch_add_source(paths[i]);
        g_batch_texs.push(Texture { 0, 0, 0, 0, 0 });
        i = i + 1;
    }
    g_batch_total = g_batch_len.len;
    g_batch_active = g_batch_total > 0;
    return g_batch_total as i32;
}

/// Open a batch over in-memory encoded bytes (embed_file data, the
/// exact image_load_mem decode) — the cwd-free twin of
/// batch_begin_paths (the tests run on it; the editor's glTF embedded
/// images will ride the same shape in v1.1). Same unit semantics; the
/// bytes are copied, so the caller's array need not outlive the call.
/// This example uses a one-pixel binary PPM.
/// Example:
///     let data: const u8[:] = "P6\n1 1\n255\nRGB";
///     let n = assets::batch_begin_mem(0, [data], true, true);
fn batch_begin_mem(device: u64, datas: const (const u8[:])[:],
                   srgb: bool, want_mips: bool) -> i32 {
    batch_close();
    g_batch_mem = true;
    g_batch_dev = device;
    g_batch_srgb = srgb;
    g_batch_mips = want_mips;
    g_batch_done = 0;
    var i = 0;
    while i < datas.len {
        batch_add_source(datas[i]);
        g_batch_texs.push(Texture { 0, 0, 0, 0, 0 });
        i = i + 1;
    }
    g_batch_total = g_batch_len.len;
    g_batch_active = g_batch_total > 0;
    return g_batch_total as i32;
}

/// Process the next unit of the open batch: decode (path or mem, per
/// the begin entry point), issue the upload (async staging ring —
/// texture_wait before sampling), release the CPU image (the batch's
/// CPU footprint stays flat), advance progress by one. Returns true
/// when this call did work, false when the batch is exhausted or
/// closed (no work happened); the editor drives this once per frame
/// (or in a tight loop — both are valid).
/// Example:
///     while assets::batch_step() { }
fn batch_step() -> bool {
    if !g_batch_active || g_batch_next >= g_batch_total { return false; }
    let i = g_batch_next;
    let off = g_batch_off[i];
    let src = g_batch_data[off..off + g_batch_len[i]];
    var img = Image { 0, 0, 0 };
    if g_batch_mem {
        img = image_load_mem(src);
    } else {
        img = image_load(src);
    }
    let tex = texture_upload(g_batch_dev, img, g_batch_srgb, g_batch_mips);
    image_destroy(img);   // the GPU copy lives in the Texture now
    g_batch_texs[i] = tex;
    g_batch_next = i + 1;
    g_batch_done = g_batch_next;
    return true;
}

/// The batch's textures so far (index-aligned with the sources; a
/// not-yet-stepped or failed slot is handle 0) — a copy, safe to hold
/// across the next begin. Valid during stepping and after; the caller
/// texture_wait()s each before sampling.
/// Example:
///     let texs = assets::batch_textures();
fn batch_textures() -> Texture[>..] {
    return copy(g_batch_texs);
}

/// The open batch's progress snapshot (R-ASSET-8's editor surface):
/// poll between batch_step calls — done advances monotonically, total
/// stays fixed, stage is BATCH_STAGE_IDLE until a batch opens and
/// BATCH_STAGE_UPLOAD while one is mid-flight or finished-but-open.
/// Example:
///     let p = assets::progress();
fn progress() -> LoadProgress {
    var stage = BATCH_STAGE_IDLE;
    if g_batch_active { stage = BATCH_STAGE_UPLOAD; }
    return LoadProgress { g_batch_active, stage, g_batch_done, g_batch_total };
}

/// Close the open batch (idempotent): the copied sources are released;
/// the textures stay queryable via batch_textures() until the next
/// begin, and progress reports inactive with the final done/total. The
/// editor calls this after the last texture_wait.
/// Example:
///     assets::batch_finish();
fn batch_finish() {
    batch_close();
}

// === glTF import (eng_gltf shim, M1-T3) =========================================
//
// Vendored cgltf (pinned commit — ADR-03) parses .glb/.gltf into flat,
// engine-owned descriptors behind 1-based u64 handles (0 = failure,
// last_error() has the reason). Everything is flattened at load: node
// tree as parent/child indices (DESIGN §11's iterative walk — no
// pointer chasing, no Goose recursion), primitive attributes as dense
// f32 arrays, material PBR factors + texture slots, skin joints +
// inverse bind matrices, animation channel times/values. Malformed
// input (bad container, invalid JSON, out-of-range bufferViews, sparse
// accessors, Draco/meshopt compression) is a clean handle-0 error,
// never a crash — the ASan fuzz gate in ctest is the regression test.
//
// Images are NOT decoded here: image_uri() exposes the reference (""
// for embedded bufferView images); pair with image_load/image_load_mem
// when the renderer needs pixels (M1-T5).

extern fn eng_gltf_load(path: const u8[:]) -> u64 = "eng_gltf_load";
extern fn eng_gltf_load_mem(data: const u8[:]) -> u64 = "eng_gltf_load_mem";
extern fn eng_gltf_destroy(doc: u64) = "eng_gltf_destroy";

extern fn eng_gltf_mesh_count(doc: u64) -> i32 = "eng_gltf_mesh_count";
extern fn eng_gltf_prim_count(doc: u64, mesh: i32) -> i32 = "eng_gltf_prim_count";
extern fn eng_gltf_material_count(doc: u64) -> i32 = "eng_gltf_material_count";
extern fn eng_gltf_node_count(doc: u64) -> i32 = "eng_gltf_node_count";
extern fn eng_gltf_scene_count(doc: u64) -> i32 = "eng_gltf_scene_count";
extern fn eng_gltf_skin_count(doc: u64) -> i32 = "eng_gltf_skin_count";
extern fn eng_gltf_anim_count(doc: u64) -> i32 = "eng_gltf_anim_count";
extern fn eng_gltf_image_count(doc: u64) -> i32 = "eng_gltf_image_count";

extern fn eng_gltf_mesh_name(doc: u64, mesh: i32, out: u8[:]) -> i64 = "eng_gltf_mesh_name";
extern fn eng_gltf_material_name(doc: u64, mat: i32, out: u8[:]) -> i64 = "eng_gltf_material_name";
extern fn eng_gltf_node_name(doc: u64, node: i32, out: u8[:]) -> i64 = "eng_gltf_node_name";
extern fn eng_gltf_skin_name(doc: u64, skin: i32, out: u8[:]) -> i64 = "eng_gltf_skin_name";
extern fn eng_gltf_anim_name(doc: u64, anim: i32, out: u8[:]) -> i64 = "eng_gltf_anim_name";
extern fn eng_gltf_image_uri(doc: u64, image: i32, out: u8[:]) -> i64 = "eng_gltf_image_uri";

extern fn eng_gltf_prim_vert_count(doc: u64, mesh: i32, prim: i32) -> i64 = "eng_gltf_prim_vert_count";
extern fn eng_gltf_prim_index_count(doc: u64, mesh: i32, prim: i32) -> i64 = "eng_gltf_prim_index_count";
extern fn eng_gltf_prim_material(doc: u64, mesh: i32, prim: i32) -> i32 = "eng_gltf_prim_material";
extern fn eng_gltf_prim_indices(doc: u64, mesh: i32, prim: i32, out: u32[:]) -> i64 = "eng_gltf_prim_indices";
extern fn eng_gltf_prim_attr_count(doc: u64, mesh: i32, prim: i32) -> i32 = "eng_gltf_prim_attr_count";
extern fn eng_gltf_prim_attr_semantic(doc: u64, mesh: i32, prim: i32, attr: i32) -> i32 = "eng_gltf_prim_attr_semantic";
extern fn eng_gltf_prim_attr_components(doc: u64, mesh: i32, prim: i32, attr: i32) -> i32 = "eng_gltf_prim_attr_components";
extern fn eng_gltf_prim_attr_floats(doc: u64, mesh: i32, prim: i32, attr: i32) -> i64 = "eng_gltf_prim_attr_floats";
extern fn eng_gltf_prim_attr_data(doc: u64, mesh: i32, prim: i32, attr: i32, out: f32[:]) -> i64 = "eng_gltf_prim_attr_data";

extern fn eng_gltf_material_pbr(doc: u64, mat: i32, out: f32[:]) -> i64 = "eng_gltf_material_pbr";
extern fn eng_gltf_material_alpha_mode(doc: u64, mat: i32) -> i32 = "eng_gltf_material_alpha_mode";
extern fn eng_gltf_material_tex_count(doc: u64, mat: i32) -> i32 = "eng_gltf_material_tex_count";
extern fn eng_gltf_material_tex(doc: u64, mat: i32, i: i32) -> i64 = "eng_gltf_material_tex";

extern fn eng_gltf_node_parent(doc: u64, node: i32) -> i32 = "eng_gltf_node_parent";
extern fn eng_gltf_node_child_count(doc: u64, node: i32) -> i32 = "eng_gltf_node_child_count";
extern fn eng_gltf_node_child(doc: u64, node: i32, i: i32) -> i32 = "eng_gltf_node_child";
extern fn eng_gltf_node_mesh(doc: u64, node: i32) -> i32 = "eng_gltf_node_mesh";
extern fn eng_gltf_node_skin(doc: u64, node: i32) -> i32 = "eng_gltf_node_skin";
extern fn eng_gltf_node_transform(doc: u64, node: i32, out: f32[:]) -> i64 = "eng_gltf_node_transform";
extern fn eng_gltf_scene_root_count(doc: u64, scene: i32) -> i32 = "eng_gltf_scene_root_count";
extern fn eng_gltf_scene_root(doc: u64, scene: i32, i: i32) -> i32 = "eng_gltf_scene_root";

extern fn eng_gltf_skin_joint_count(doc: u64, skin: i32) -> i32 = "eng_gltf_skin_joint_count";
extern fn eng_gltf_skin_joint(doc: u64, skin: i32, i: i32) -> i32 = "eng_gltf_skin_joint";
extern fn eng_gltf_skin_ibm(doc: u64, skin: i32, joint: i32, out: f32[:]) -> i64 = "eng_gltf_skin_ibm";

extern fn eng_gltf_anim_chan_count(doc: u64, anim: i32) -> i32 = "eng_gltf_anim_chan_count";
extern fn eng_gltf_anim_chan_node(doc: u64, anim: i32, chan: i32) -> i32 = "eng_gltf_anim_chan_node";
extern fn eng_gltf_anim_chan_path(doc: u64, anim: i32, chan: i32) -> i32 = "eng_gltf_anim_chan_path";
extern fn eng_gltf_anim_chan_interp(doc: u64, anim: i32, chan: i32) -> i32 = "eng_gltf_anim_chan_interp";
extern fn eng_gltf_anim_keys(doc: u64, anim: i32, chan: i32) -> i64 = "eng_gltf_anim_keys";
extern fn eng_gltf_anim_values_count(doc: u64, anim: i32, chan: i32) -> i64 = "eng_gltf_anim_values_count";
extern fn eng_gltf_anim_times(doc: u64, anim: i32, chan: i32, out: f32[:]) -> i64 = "eng_gltf_anim_times";
extern fn eng_gltf_anim_values(doc: u64, anim: i32, chan: i32, out: f32[:]) -> i64 = "eng_gltf_anim_values";

/// Attribute semantic codes (eng_gltf.h). TEXCOORD_i = 3 + i,
/// COLOR_i = 100 + i, JOINTS_i = 150 + i, WEIGHTS_i = 200 + i
/// (i < 48); -1 = semantic the shim could not map.
const ATTR_POSITION:  i32 = 0;
const ATTR_NORMAL:    i32 = 1;
const ATTR_TANGENT:   i32 = 2;
const ATTR_TEXCOORD0: i32 = 3; // TEXCOORD_i = 3 + i (set 0 only for now)
const ATTR_JOINTS0:   i32 = 150; // JOINTS_i = 150 + i (M3-T2 skinning)
const ATTR_WEIGHTS0:  i32 = 200; // WEIGHTS_i = 200 + i (M3-T2 skinning)

/// Animation channel target paths.
const PATH_TRANSLATION: i32 = 0;
const PATH_ROTATION:    i32 = 1;
const PATH_SCALE:       i32 = 2;
const PATH_WEIGHTS:     i32 = 3;

/// Animation interpolation modes.
const INTERP_LINEAR:      i32 = 0;
const INTERP_STEP:        i32 = 1;
const INTERP_CUBICSPLINE: i32 = 2;

/// Material texture slots. gltf_material_tex packs one slot entry into
/// an i64: (slot << 32) | image index (-1 = the slot has no image).
const TEX_BASE_COLOR:     i32 = 0;
const TEX_METALLIC_ROUGH: i32 = 1;
const TEX_NORMAL:         i32 = 2;
const TEX_OCCLUSION:      i32 = 3;
const TEX_EMISSIVE:       i32 = 4;

/// A loaded glTF document (handle 0 = load failed; last_error() has
/// the reason). Destroy with gltf_destroy — double-destroy is a no-op.
struct GltfDoc {
    handle: u64,
}

/// Load and parse a .glb/.gltf file from disk. GltfDoc.handle 0
/// = failure (reason via last_error); gltf_destroy releases it.
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
fn gltf_load(path: const u8[:]) -> GltfDoc {
    return GltfDoc { eng_gltf_load(path) };
}

/// Self-contained files only (.glb, or .gltf whose buffers are data:
/// URIs) — a .gltf referencing sibling files has no directory to
/// resolve against, so it fails cleanly here (use gltf_load).
/// Example:
///     var data: u8[>..] = [];
///     var doc = assets::gltf_load_mem(data);
fn gltf_load_mem(data: const u8[:]) -> GltfDoc {
    return GltfDoc { eng_gltf_load_mem(data) };
}

/// Release a document's native buffers — the GltfDoc is unusable after.
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     assets::gltf_destroy(doc);
fn gltf_destroy(doc: GltfDoc) {
    if doc.handle != 0 { eng_gltf_destroy(doc.handle); }
}

/// Meshes in the document.
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let n = assets::gltf_mesh_count(doc);
fn gltf_mesh_count(doc: GltfDoc) -> i32 { return eng_gltf_mesh_count(doc.handle); }
/// Primitives in mesh `mesh`.
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let n = assets::gltf_prim_count(doc, 0);
fn gltf_prim_count(doc: GltfDoc, mesh: i32) -> i32 { return eng_gltf_prim_count(doc.handle, mesh); }
/// Materials in the document.
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let n = assets::gltf_material_count(doc);
fn gltf_material_count(doc: GltfDoc) -> i32 { return eng_gltf_material_count(doc.handle); }
/// Nodes in the document (the flattened hierarchy).
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let n = assets::gltf_node_count(doc);
fn gltf_node_count(doc: GltfDoc) -> i32 { return eng_gltf_node_count(doc.handle); }
/// Scenes in the document.
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let n = assets::gltf_scene_count(doc);
fn gltf_scene_count(doc: GltfDoc) -> i32 { return eng_gltf_scene_count(doc.handle); }
/// Skins in the document.
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let n = assets::gltf_skin_count(doc);
fn gltf_skin_count(doc: GltfDoc) -> i32 { return eng_gltf_skin_count(doc.handle); }
/// Animations in the document.
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let n = assets::gltf_anim_count(doc);
fn gltf_anim_count(doc: GltfDoc) -> i32 { return eng_gltf_anim_count(doc.handle); }
/// Images in the document.
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let n = assets::gltf_image_count(doc);
fn gltf_image_count(doc: GltfDoc) -> i32 { return eng_gltf_image_count(doc.handle); }

// Names/URIs: up to 255 bytes (longer names truncate); empty when the
// element is unnamed or the image is embedded (bufferView, no URI).
/// Mesh `mesh`'s name (empty if unnamed).
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let nm = assets::gltf_mesh_name(doc, 0);
fn gltf_mesh_name(doc: GltfDoc, mesh: i32) -> u8[>..] {
    var out: u8[>..] = [];
    if doc.handle == 0 { return out; }
    out.resize(256, 0);
    let n = eng_gltf_mesh_name(doc.handle, mesh, out);
    if n < 0 { out.resize(0, 0); return out; }
    out.resize(n, 0);
    return out;
}

/// Material `mat`'s name (empty if unnamed).
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let nm = assets::gltf_material_name(doc, 0);
fn gltf_material_name(doc: GltfDoc, mat: i32) -> u8[>..] {
    var out: u8[>..] = [];
    if doc.handle == 0 { return out; }
    out.resize(256, 0);
    let n = eng_gltf_material_name(doc.handle, mat, out);
    if n < 0 { out.resize(0, 0); return out; }
    out.resize(n, 0);
    return out;
}

/// Node `node`'s name (empty if unnamed).
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let nm = assets::gltf_node_name(doc, 0);
fn gltf_node_name(doc: GltfDoc, node: i32) -> u8[>..] {
    var out: u8[>..] = [];
    if doc.handle == 0 { return out; }
    out.resize(256, 0);
    let n = eng_gltf_node_name(doc.handle, node, out);
    if n < 0 { out.resize(0, 0); return out; }
    out.resize(n, 0);
    return out;
}

/// Skin `skin`'s name (empty if unnamed).
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let nm = assets::gltf_skin_name(doc, 0);
fn gltf_skin_name(doc: GltfDoc, skin: i32) -> u8[>..] {
    var out: u8[>..] = [];
    if doc.handle == 0 { return out; }
    out.resize(256, 0);
    let n = eng_gltf_skin_name(doc.handle, skin, out);
    if n < 0 { out.resize(0, 0); return out; }
    out.resize(n, 0);
    return out;
}

/// Animation `anim`'s name (empty if unnamed).
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let nm = assets::gltf_anim_name(doc, 0);
fn gltf_anim_name(doc: GltfDoc, anim: i32) -> u8[>..] {
    var out: u8[>..] = [];
    if doc.handle == 0 { return out; }
    out.resize(256, 0);
    let n = eng_gltf_anim_name(doc.handle, anim, out);
    if n < 0 { out.resize(0, 0); return out; }
    out.resize(n, 0);
    return out;
}

/// Image `image`'s URI — embedded (bufferView) images copy 0 bytes.
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let uri = assets::gltf_image_uri(doc, 0);
fn gltf_image_uri(doc: GltfDoc, image: i32) -> u8[>..] {
    var out: u8[>..] = [];
    if doc.handle == 0 { return out; }
    out.resize(256, 0);
    let n = eng_gltf_image_uri(doc.handle, image, out);
    if n < 0 { out.resize(0, 0); return out; }
    out.resize(n, 0);
    return out;
}

/// Primitive geometry: POSITION accessor count (0 = no POSITION) and
/// index count (0 = non-indexed).
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let n = assets::gltf_prim_vert_count(doc, 0, 0);
fn gltf_prim_vert_count(doc: GltfDoc, mesh: i32, prim: i32) -> i64 {
    return eng_gltf_prim_vert_count(doc.handle, mesh, prim);
}
/// Primitive `prim`'s index count (0 = non-indexed).
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let n = assets::gltf_prim_index_count(doc, 0, 0);
fn gltf_prim_index_count(doc: GltfDoc, mesh: i32, prim: i32) -> i64 {
    return eng_gltf_prim_index_count(doc.handle, mesh, prim);
}
/// Material index of a primitive (-1 = none).
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let m = assets::gltf_prim_material(doc, 0, 0);
fn gltf_prim_material(doc: GltfDoc, mesh: i32, prim: i32) -> i32 {
    return eng_gltf_prim_material(doc.handle, mesh, prim);
}

/// The primitive's indices as u32 (empty on a non-indexed primitive or
/// a failed copy).
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     var idx = assets::gltf_prim_indices(doc, 0, 0);
fn gltf_prim_indices(doc: GltfDoc, mesh: i32, prim: i32) -> u32[>..] {
    var out: u32[>..] = [];
    if doc.handle == 0 { return out; }
    let n = eng_gltf_prim_index_count(doc.handle, mesh, prim);
    if n <= 0 { return out; }
    out.resize(n, 0);
    let got = eng_gltf_prim_indices(doc.handle, mesh, prim, out);
    if got != n { out.resize(0, 0); }
    return out;
}

/// Attributes on primitive `prim`.
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let n = assets::gltf_prim_attr_count(doc, 0, 0);
fn gltf_prim_attr_count(doc: GltfDoc, mesh: i32, prim: i32) -> i32 {
    return eng_gltf_prim_attr_count(doc.handle, mesh, prim);
}
/// Attribute `attr`'s semantic (an ATTR_* code).
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let s = assets::gltf_prim_attr_semantic(doc, 0, 0, 0);
fn gltf_prim_attr_semantic(doc: GltfDoc, mesh: i32, prim: i32, attr: i32) -> i32 {
    return eng_gltf_prim_attr_semantic(doc.handle, mesh, prim, attr);
}
/// Components per vertex of attribute `attr` (1..4).
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let c = assets::gltf_prim_attr_components(doc, 0, 0, 0);
fn gltf_prim_attr_components(doc: GltfDoc, mesh: i32, prim: i32, attr: i32) -> i32 {
    return eng_gltf_prim_attr_components(doc.handle, mesh, prim, attr);
}

/// One attribute's dense float data (components * count floats; empty
/// on a failed copy).
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     var data = assets::gltf_prim_attr_data(doc, 0, 0, 0);
fn gltf_prim_attr_data(doc: GltfDoc, mesh: i32, prim: i32, attr: i32) -> f32[>..] {
    var out: f32[>..] = [];
    if doc.handle == 0 { return out; }
    let n = eng_gltf_prim_attr_floats(doc.handle, mesh, prim, attr);
    if n <= 0 { return out; }
    out.resize(n, 0.0);
    let got = eng_gltf_prim_attr_data(doc.handle, mesh, prim, attr, out);
    if got != n { out.resize(0, 0.0); }
    return out;
}

/// True when the material's glTF alphaMode is BLEND: draw it with a
/// blended pipeline after the opaque meshes. False on an invalid index.
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let decal = assets::gltf_material_blends(doc, 0);
fn gltf_material_blends(doc: GltfDoc, mat: i32) -> bool {
    return doc.handle != 0
        && eng_gltf_material_alpha_mode(doc.handle, mat) == 2;
}

/// PBR metallic-roughness factors: 9 floats — baseColor[0..3],
/// metallic[4], roughness[5], emissive[6..8] (glTF defaults when the
/// file omits them). Empty on a failed copy.
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     var pbr = assets::gltf_material_pbr(doc, 0);
fn gltf_material_pbr(doc: GltfDoc, mat: i32) -> f32[>..] {
    var out: f32[>..] = [];
    if doc.handle == 0 { return out; }
    out.resize(9, 0.0);
    let got = eng_gltf_material_pbr(doc.handle, mat, out);
    if got != 9 { out.resize(0, 0.0); }
    return out;
}

/// Texture slots on material `mat`.
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let n = assets::gltf_material_tex_count(doc, 0);
fn gltf_material_tex_count(doc: GltfDoc, mat: i32) -> i32 {
    return eng_gltf_material_tex_count(doc.handle, mat);
}
/// One packed texture slot: (slot << 32) | image index (-1 = no image).
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let t = assets::gltf_material_tex(doc, 0, 0);
fn gltf_material_tex(doc: GltfDoc, mat: i32, i: i32) -> i64 {
    return eng_gltf_material_tex(doc.handle, mat, i);
}

// Node tree: parent/child indices, mesh/skin refs, local TRS transform.
/// Node `node`'s parent (-1 = root or invalid).
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let p = assets::gltf_node_parent(doc, 0);
fn gltf_node_parent(doc: GltfDoc, node: i32) -> i32 {
    return eng_gltf_node_parent(doc.handle, node);
}
/// Children of node `node`.
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let n = assets::gltf_node_child_count(doc, 0);
fn gltf_node_child_count(doc: GltfDoc, node: i32) -> i32 {
    return eng_gltf_node_child_count(doc.handle, node);
}
/// Node `node`'s i-th child.
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let c = assets::gltf_node_child(doc, 0, 0);
fn gltf_node_child(doc: GltfDoc, node: i32, i: i32) -> i32 {
    return eng_gltf_node_child(doc.handle, node, i);
}
/// The mesh bound to node `node` (-1 = none).
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let m = assets::gltf_node_mesh(doc, 0);
fn gltf_node_mesh(doc: GltfDoc, node: i32) -> i32 {
    return eng_gltf_node_mesh(doc.handle, node);
}
/// The skin bound to node `node` (-1 = none).
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let s = assets::gltf_node_skin(doc, 0);
fn gltf_node_skin(doc: GltfDoc, node: i32) -> i32 {
    return eng_gltf_node_skin(doc.handle, node);
}
/// Local transform: 16 floats, column-major (stdlib mat layout).
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     var xform = assets::gltf_node_transform(doc, 0);
fn gltf_node_transform(doc: GltfDoc, node: i32) -> f32[>..] {
    var out: f32[>..] = [];
    if doc.handle == 0 { return out; }
    out.resize(16, 0.0);
    let got = eng_gltf_node_transform(doc.handle, node, out);
    if got != 16 { out.resize(0, 0.0); }
    return out;
}

/// Root nodes of scene `scene`.
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let n = assets::gltf_scene_root_count(doc, 0);
fn gltf_scene_root_count(doc: GltfDoc, scene: i32) -> i32 {
    return eng_gltf_scene_root_count(doc.handle, scene);
}
/// Scene `scene`'s i-th root node.
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let r = assets::gltf_scene_root(doc, 0, 0);
fn gltf_scene_root(doc: GltfDoc, scene: i32, i: i32) -> i32 {
    return eng_gltf_scene_root(doc.handle, scene, i);
}

// Skins: joint node indices + inverse bind matrices (16 floats,
// column-major; identities when the file omits inverseBindMatrices).
/// Joints in skin `skin`.
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let n = assets::gltf_skin_joint_count(doc, 0);
fn gltf_skin_joint_count(doc: GltfDoc, skin: i32) -> i32 {
    return eng_gltf_skin_joint_count(doc.handle, skin);
}
/// Skin `skin`'s i-th joint node.
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let j = assets::gltf_skin_joint(doc, 0, 0);
fn gltf_skin_joint(doc: GltfDoc, skin: i32, i: i32) -> i32 {
    return eng_gltf_skin_joint(doc.handle, skin, i);
}
/// Joint `joint`'s inverse bind matrix (16 floats, column-major;
/// identity if the skin carries none).
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     var ibm = assets::gltf_skin_ibm(doc, 0, 0);
fn gltf_skin_ibm(doc: GltfDoc, skin: i32, joint: i32) -> f32[>..] {
    var out: f32[>..] = [];
    if doc.handle == 0 { return out; }
    out.resize(16, 0.0);
    let got = eng_gltf_skin_ibm(doc.handle, skin, joint, out);
    if got != 16 { out.resize(0, 0.0); }
    return out;
}

// Animations: channels target (node, path) with interpolation +
// keyframe times/values. values is the raw output accessor's floats
// (LINEAR translation/scale 3, rotation 4 per key; CUBICSPLINE 3x).
/// Channels in animation `anim`.
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let n = assets::gltf_anim_chan_count(doc, 0);
fn gltf_anim_chan_count(doc: GltfDoc, anim: i32) -> i32 {
    return eng_gltf_anim_chan_count(doc.handle, anim);
}
/// Channel `chan`'s target node.
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let nd = assets::gltf_anim_chan_node(doc, 0, 0);
fn gltf_anim_chan_node(doc: GltfDoc, anim: i32, chan: i32) -> i32 {
    return eng_gltf_anim_chan_node(doc.handle, anim, chan);
}
/// Channel `chan`'s target path (a PATH_* code).
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let p = assets::gltf_anim_chan_path(doc, 0, 0);
fn gltf_anim_chan_path(doc: GltfDoc, anim: i32, chan: i32) -> i32 {
    return eng_gltf_anim_chan_path(doc.handle, anim, chan);
}
/// Channel `chan`'s interpolation (an INTERP_* code).
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let i = assets::gltf_anim_chan_interp(doc, 0, 0);
fn gltf_anim_chan_interp(doc: GltfDoc, anim: i32, chan: i32) -> i32 {
    return eng_gltf_anim_chan_interp(doc.handle, anim, chan);
}
/// Keyframe count of channel `chan`.
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let k = assets::gltf_anim_keys(doc, 0, 0);
fn gltf_anim_keys(doc: GltfDoc, anim: i32, chan: i32) -> i64 {
    return eng_gltf_anim_keys(doc.handle, anim, chan);
}
/// Channel `chan`'s key times (seconds).
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     var times = assets::gltf_anim_times(doc, 0, 0);
fn gltf_anim_times(doc: GltfDoc, anim: i32, chan: i32) -> f32[>..] {
    var out: f32[>..] = [];
    if doc.handle == 0 { return out; }
    let n = eng_gltf_anim_keys(doc.handle, anim, chan);
    if n <= 0 { return out; }
    out.resize(n, 0.0);
    let got = eng_gltf_anim_times(doc.handle, anim, chan, out);
    if got != n { out.resize(0, 0.0); }
    return out;
}
/// Channel `chan`'s key values (the raw accessor floats).
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     var vals = assets::gltf_anim_values(doc, 0, 0);
fn gltf_anim_values(doc: GltfDoc, anim: i32, chan: i32) -> f32[>..] {
    var out: f32[>..] = [];
    if doc.handle == 0 { return out; }
    let n = eng_gltf_anim_values_count(doc.handle, anim, chan);
    if n <= 0 { return out; }
    out.resize(n, 0.0);
    let got = eng_gltf_anim_values(doc.handle, anim, chan, out);
    if got != n { out.resize(0, 0.0); }
    return out;
}

// === GPU mesh import (M1-T5, ADR-04) ===========================================
//
// glTF primitive -> interleaved vertex buffer + u32 index buffer on the
// GPU through eng_render's staging ring (R-ASSET-3/5). The vertex
// format is fixed — MESH_VERTEX_FLOATS floats {pos:3, nrm:3, tan:4,
// uv:2}, 48 bytes (eng_render.h) — and attributes the file lacks are
// zeros; TANGENT keeps glTF's handedness.w (M1-T7: the PBR pass's
// tangent-space normals need it — a missing TANGENT stays zero-length,
// which the shader reads as "no usable tangent"). Meshes are
// transform-agnostic and shared: ADR-04 keeps transforms CPU-side and
// draws per node, so one upload serves every node referencing the
// mesh, and gltf_scene_draws walks the scene graph into one draw per
// primitive instance carrying its world matrix.
//
// Uploads are async (staging ring + fence, like textures): wait with
// mesh_wait() before first use. The draw path that binds these buffers
// (vertex input + vkCmdDrawIndexed) arrives with M1-T7.

extern fn eng_render_mesh_create(device: u64, verts: f32[:], vert_count: i64, indices: u32[:], index_count: i64) -> u64 = "eng_render_mesh_create";
extern fn eng_render_mesh_create_skin(device: u64, verts: f32[:], vert_count: i64, indices: u32[:], index_count: i64, skin: f32[:]) -> u64 = "eng_render_mesh_create_skin";
extern fn eng_render_mesh_wait(mesh: u64) -> i32 = "eng_render_mesh_wait";
extern fn eng_render_mesh_fence_done(mesh: u64) -> i32 = "eng_render_mesh_fence_done";
extern fn eng_render_mesh_readback(mesh: u64, verts: f32[:], indices: u32[:]) -> i32 = "eng_render_mesh_readback";
extern fn eng_render_mesh_destroy(mesh: u64) = "eng_render_mesh_destroy";
extern fn eng_render_mesh_live_count() -> i32 = "eng_render_mesh_live_count";

/// Interleaved floats per vertex (mirror ENG_RENDER_MESH_VERTEX_FLOATS:
/// {pos:3, nrm:3, tan:4, uv:2} = 48 bytes).
const MESH_VERTEX_FLOATS: i64 = 12;

/// Interleaved skin floats per vertex (mirror ENG_RENDER_MESH_SKIN_FLOATS:
/// {joints:4, weights:4} = 32 bytes; M3-T2).
const MESH_SKIN_FLOATS: i64 = 8;

// private: the attribute reader's element accessor.
/// One attribute's component-k float of vertex v, zero-filled when the
/// attribute is missing, short, or narrower than k (comp = its component
/// count, 0 = absent).
fn attr_at(data: f32[:], v: i64, comp: i64, k: i64) -> f32 {
    if comp <= k || data.len < (v + 1) * comp { return 0.0; }
    return data[v * comp + k];
}

/// Attribute index by semantic within a primitive (-1 = not present).
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let a = assets::gltf_prim_attr_find(doc, 0, 0, assets::ATTR_POSITION);
fn gltf_prim_attr_find(doc: GltfDoc, mesh: i32, prim: i32, semantic: i32) -> i32 {
    let n = gltf_prim_attr_count(doc, mesh, prim);
    var i: i32 = 0;
    while i < n {
        if gltf_prim_attr_semantic(doc, mesh, prim, i) == semantic { return i; }
        i += 1;
    }
    return -1;
}

/// Convert one glTF primitive to the engine's interleaved vertex data:
/// MESH_VERTEX_FLOATS floats per vertex {pos:3, nrm:3, tan:4, uv:2}.
/// Missing attributes are zeros; TEXCOORD_0 contributes its first 2
/// components (a 3-component set drops the third); TANGENT contributes
/// xyz + handedness.w (a 4-component set keeps the file's w, a
/// 3-component set gets +1, no TANGENT stays zero). Empty when the
/// primitive has no POSITION or a copy failed. Indices need no
/// conversion — gltf_prim_indices already widens u8/u16/u32 sources to
/// u32.
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     var verts = assets::gltf_prim_verts(doc, 0, 0);
fn gltf_prim_verts(doc: GltfDoc, mesh: i32, prim: i32) -> f32[>..] {
    var out: f32[>..] = [];
    if doc.handle == 0 { return out; }
    let vc = gltf_prim_vert_count(doc, mesh, prim);
    if vc <= 0 { return out; }
    let pa = gltf_prim_attr_find(doc, mesh, prim, ATTR_POSITION);
    if pa < 0 { return out; }
    let pc = gltf_prim_attr_components(doc, mesh, prim, pa) as i64;
    if pc < 3 { return out; } // glTF POSITION is vec3
    let pos = gltf_prim_attr_data(doc, mesh, prim, pa);
    if pos.len < vc * 3 { return out; }
    let na = gltf_prim_attr_find(doc, mesh, prim, ATTR_NORMAL);
    let nc = gltf_prim_attr_components(doc, mesh, prim, na) as i64;
    let nrm = gltf_prim_attr_data(doc, mesh, prim, na);
    let ta = gltf_prim_attr_find(doc, mesh, prim, ATTR_TANGENT);
    let tc = gltf_prim_attr_components(doc, mesh, prim, ta) as i64;
    let tan = gltf_prim_attr_data(doc, mesh, prim, ta);
    let ua = gltf_prim_attr_find(doc, mesh, prim, ATTR_TEXCOORD0);
    let uc = gltf_prim_attr_components(doc, mesh, prim, ua) as i64;
    let uv = gltf_prim_attr_data(doc, mesh, prim, ua);
    out.resize(vc * MESH_VERTEX_FLOATS, 0.0);
    var v: i64 = 0;
    while v < vc {
        let o = v * MESH_VERTEX_FLOATS;
        out[o] = attr_at(pos, v, pc, 0);
        out[o + 1] = attr_at(pos, v, pc, 1);
        out[o + 2] = attr_at(pos, v, pc, 2);
        out[o + 3] = attr_at(nrm, v, nc, 0);
        out[o + 4] = attr_at(nrm, v, nc, 1);
        out[o + 5] = attr_at(nrm, v, nc, 2);
        out[o + 6] = attr_at(tan, v, tc, 0);
        out[o + 7] = attr_at(tan, v, tc, 1);
        out[o + 8] = attr_at(tan, v, tc, 2);
        // TANGENT.w (glTF handedness): the file's value when the
        // attribute carries 4 components, +1 when TANGENT exists but is
        // a vec3; absent TANGENT stays zero (the resize default) and
        // the PBR pass reads a zero-length tangent as degenerate.
        if ta >= 0 {
            if tc >= 4 {
                out[o + 9] = attr_at(tan, v, tc, 3);
            } else {
                out[o + 9] = 1.0;
            }
        }
        out[o + 10] = attr_at(uv, v, uc, 0);
        out[o + 11] = attr_at(uv, v, uc, 1);
        v += 1;
    }
    return out;
}

/// Interleaved skin attributes per vertex (M3-T2, R-ANIM-2):
/// vert_count * MESH_SKIN_FLOATS floats {joints:4, weights:4} from the
/// primitive's JOINTS_0 + WEIGHTS_0 (attr_data's dense-float copy
/// resolves JOINTS_0's ubyte/ushort components raw — exactly right for
/// joint indices). MISSING EITHER ATTRIBUTE -> EMPTY SLICE (a
/// mesh without skin data draws through the plain pipeline; the
/// skinning stage's wsum == 0 pass-through covers any other zero
/// weights).
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     var verts = assets::gltf_prim_skin_verts(doc, 0, 0);
fn gltf_prim_skin_verts(doc: GltfDoc, mesh: i32, prim: i32) -> f32[>..] {
    var out: f32[>..] = [];
    if doc.handle == 0 { return out; }
    let vc = gltf_prim_vert_count(doc, mesh, prim);
    if vc <= 0 { return out; }
    let ja = gltf_prim_attr_find(doc, mesh, prim, ATTR_JOINTS0);
    let wa = gltf_prim_attr_find(doc, mesh, prim, ATTR_WEIGHTS0);
    if ja < 0 || wa < 0 { return out; }
    let jc = gltf_prim_attr_components(doc, mesh, prim, ja) as i64;
    let wc = gltf_prim_attr_components(doc, mesh, prim, wa) as i64;
    if jc != 4 || wc != 4 { return out; }
    let jdata = gltf_prim_attr_data(doc, mesh, prim, ja);
    let wdata = gltf_prim_attr_data(doc, mesh, prim, wa);
    if jdata.len < vc * 4 || wdata.len < vc * 4 { return out; }
    out.resize(vc * MESH_SKIN_FLOATS, 0.0);
    var v: i64 = 0;
    while v < vc {
        let o = v * MESH_SKIN_FLOATS;
        out[o] = jdata[v * 4];
        out[o + 1] = jdata[v * 4 + 1];
        out[o + 2] = jdata[v * 4 + 2];
        out[o + 3] = jdata[v * 4 + 3];
        out[o + 4] = wdata[v * 4];
        out[o + 5] = wdata[v * 4 + 1];
        out[o + 6] = wdata[v * 4 + 2];
        out[o + 7] = wdata[v * 4 + 3];
        v += 1;
    }
    return out;
}

/// Mesh-local AABB over interleaved vertex data (the pos slots only;
/// f64 like geometry's AABB). Empty input -> degenerate box at origin.
/// Example:
///     var verts: f32[>..] = [];
///     let b = assets::mesh_bounds_of(verts);
fn mesh_bounds_of(verts: f32[:]) -> geometry::AABB {
    var lo = vec3<f64> { 0.0, 0.0, 0.0 };
    var hi = vec3<f64> { 0.0, 0.0, 0.0 };
    let n = verts.len / MESH_VERTEX_FLOATS;
    if n > 0 {
        lo = vec3<f64> { verts[0], verts[1], verts[2] };
        hi = lo;
        var v: i64 = 1;
        while v < n {
            let o = v * MESH_VERTEX_FLOATS;
            let x = verts[o] as f64;
            let y = verts[o + 1] as f64;
            let z = verts[o + 2] as f64;
            if x < lo.x { lo.x = x; }
            if y < lo.y { lo.y = y; }
            if z < lo.z { lo.z = z; }
            if x > hi.x { hi.x = x; }
            if y > hi.y { hi.y = y; }
            if z > hi.z { hi.z = z; }
            v += 1;
        }
    }
    return geometry::aabb_new(lo, hi);
}

/// An uploaded GPU mesh (handle 0 = conversion or upload failed;
/// last_error() has the reason). bounds is mesh-local (ADR-04: world
/// transforms stay CPU-side). Wait with mesh_wait() before first use.
struct GpuMesh {
    handle:      u64,
    vert_count:  i64,
    index_count: i64,
    bounds:      geometry::AABB,
    error:       bool, // handle 0: conversion or upload failed
}

// private: the GpuMesh failure constructor — every
// private: conversion/upload refusal path returns it.
fn gpu_mesh_failed(vc: i64, ic: i64, bounds: geometry::AABB) -> GpuMesh {
    return GpuMesh { 0, vc, ic, bounds, true };
}

/// Convert + upload one glTF primitive (async staging-ring upload,
/// R-ASSET-3/5; always uploads — gltf_scene_draws does the dedup).
/// Indexed primitives only: a non-indexed primitive fails cleanly
/// (handle 0) rather than expanding here.
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     var d = render::init(false, "");
///     var m = assets::gltf_prim_to_gpu(doc, 0, 0, d.handle);
fn gltf_prim_to_gpu(doc: GltfDoc, mesh: i32, prim: i32, device: u64) -> GpuMesh {
    let verts = gltf_prim_verts(doc, mesh, prim);
    let idx = gltf_prim_indices(doc, mesh, prim);
    let vc = verts.len / MESH_VERTEX_FLOATS;
    let bounds = mesh_bounds_of(verts);
    if verts.len == 0 || vc * MESH_VERTEX_FLOATS != verts.len {
        return gpu_mesh_failed(vc, idx.len, bounds);
    }
    if idx.len == 0 { return gpu_mesh_failed(vc, 0, bounds); }
    let h = eng_render_mesh_create(device, verts, vc, idx, idx.len);
    if h == 0 { return gpu_mesh_failed(vc, idx.len, bounds); }
    return GpuMesh { h, vc, idx.len, bounds, false };
}

/// Upload caller-provided interleaved vertex + index data (M1-T7: the
/// procedural test spheres; the glTF path above is the asset-side
/// caller). verts = vert_count * MESH_VERTEX_FLOATS floats
/// {pos:3, nrm:3, tan:4, uv:2}; indices u32. Async staging-ring upload
/// (R-ASSET-3): wait with mesh_wait() before first use. handle 0 on
/// failure (reason in last_error via the engine's error channel).
/// Example:
///     var d = render::init(false, "");
///     var verts: f32[>..] = [];
///     var idx: u32[>..] = [];
///     var m = assets::mesh_upload(d.handle, verts, 0, idx, 0);
fn mesh_upload(device: u64, verts: f32[:], vert_count: i64,
               idx: u32[:], index_count: i64) -> GpuMesh {
    let bounds = mesh_bounds_of(verts);
    let vc = verts.len / MESH_VERTEX_FLOATS;
    if verts.len == 0 || vc != vert_count
        || vc * MESH_VERTEX_FLOATS != verts.len {
        return gpu_mesh_failed(vert_count, index_count, bounds);
    }
    if idx.len != index_count {
        return gpu_mesh_failed(vert_count, index_count, bounds);
    }
    let h = eng_render_mesh_create(device, verts, vert_count, idx, index_count);
    if h == 0 { return gpu_mesh_failed(vert_count, index_count, bounds); }
    return GpuMesh { h, vert_count, index_count, bounds, false };
}

/// Upload a skinned mesh (M3-T2, R-ANIM-2): verts/vert_count/idx as
/// mesh_upload, plus `skin` = vert_count * MESH_SKIN_FLOATS floats
/// {joints:4, weights:4} (gltf_prim_skin_verts' layout). An empty skin
/// slice uploads the plain mesh (one call site serves both). Drawable
/// only through render's mesh_pipeline_skin (vertex_input == 2).
/// Example:
///     var d = render::init(false, "");
///     var verts: f32[>..] = [];
///     var skin: f32[>..] = [];
///     var idx: u32[>..] = [];
///     var m = assets::mesh_upload_skin(d.handle, verts, 0, skin, idx, 0);
fn mesh_upload_skin(device: u64, verts: f32[:], vert_count: i64,
                    skin: f32[:], idx: u32[:], index_count: i64) -> GpuMesh {
    let bounds = mesh_bounds_of(verts);
    let vc = verts.len / MESH_VERTEX_FLOATS;
    if verts.len == 0 || vc != vert_count
        || vc * MESH_VERTEX_FLOATS != verts.len {
        return gpu_mesh_failed(vert_count, index_count, bounds);
    }
    if idx.len != index_count {
        return gpu_mesh_failed(vert_count, index_count, bounds);
    }
    if skin.len != 0 && (vc * MESH_SKIN_FLOATS != skin.len) {
        return gpu_mesh_failed(vert_count, index_count, bounds);
    }
    let h = eng_render_mesh_create_skin(device, verts, vert_count, idx,
                                        index_count, skin);
    if h == 0 { return gpu_mesh_failed(vert_count, index_count, bounds); }
    return GpuMesh { h, vert_count, index_count, bounds, false };
}

/// Block until the upload fence signals (idempotent). true = done.
/// Example:
///     var m = assets::GpuMesh { .. };
///     let ready = assets::mesh_wait(m);
fn mesh_wait(m: GpuMesh) -> bool {
    if m.handle == 0 { return false; }
    return eng_render_mesh_wait(m.handle) == 0;
}

/// Non-blocking: true once the upload has been waited (invalid handles
/// report false).
/// Example:
///     var m = assets::GpuMesh { .. };
///     let done = assets::mesh_fence_done(m);
fn mesh_fence_done(m: GpuMesh) -> bool {
    if m.handle == 0 { return false; }
    return eng_render_mesh_fence_done(m.handle) == 1;
}

/// Copy the vertex buffer back to the host (blocking one-shot staging —
/// test/debug path, not per-frame). Empty on failure. The C readback
/// validates both output slices, so the index side rides along as a
/// correctly-sized dummy.
/// Example:
///     var m = assets::GpuMesh { .. };
///     var verts = assets::mesh_readback_verts(m);
fn mesh_readback_verts(m: GpuMesh) -> f32[>..] {
    var out: f32[>..] = [];
    if m.handle == 0 || m.vert_count <= 0 { return out; }
    out.resize(m.vert_count * MESH_VERTEX_FLOATS, 0.0);
    var dummy: u32[>..] = [];
    dummy.resize(m.index_count, 0);
    if eng_render_mesh_readback(m.handle, out, dummy) != 0 { out.resize(0, 0); }
    return out;
}

/// Copy the index buffer back (blocking; see mesh_readback_verts).
/// Example:
///     var m = assets::GpuMesh { .. };
///     var idx = assets::mesh_readback_indices(m);
fn mesh_readback_indices(m: GpuMesh) -> u32[>..] {
    var out: u32[>..] = [];
    if m.handle == 0 || m.index_count <= 0 { return out; }
    out.resize(m.index_count, 0);
    var dummy: f32[>..] = [];
    dummy.resize(m.vert_count * MESH_VERTEX_FLOATS, 0.0);
    if eng_render_mesh_readback(m.handle, dummy, out) != 0 { out.resize(0, 0); }
    return out;
}

/// Destroy the mesh (waits a pending upload first); safe on handle 0.
/// Example:
///     var m = assets::GpuMesh { .. };
///     assets::mesh_destroy(m);
fn mesh_destroy(m: GpuMesh) {
    if m.handle != 0 { eng_render_mesh_destroy(m.handle); }
}

// --- scene graph -> draws (ADR-04) --------------------------------------------

/// Identity float4x4 (mat's own identity let isn't cross-module
/// visible; same value — columns, ADR-01).
/// Example:
///     let m = assets::mat4_identity();
fn mat4_identity() -> vec4<f32>[4] {
    return [vec4<f32> { 1.0, 0.0, 0.0, 0.0 }, vec4<f32> { 0.0, 1.0, 0.0, 0.0 },
            vec4<f32> { 0.0, 0.0, 1.0, 0.0 }, vec4<f32> { 0.0, 0.0, 0.0, 1.0 }];
}

/// Flat column-major 16 floats (gltf_node_transform / eng_gltf layout)
/// -> stdlib mat's float4x4 (array of columns, ADR-01). Short input:
/// identity (a failed transform copy must not poison the walk).
/// Example:
///     var f: f32[>..] = [];
///     let m = assets::mat4_of(f);
fn mat4_of(f: f32[:]) -> vec4<f32>[4] {
    if f.len < 16 { return mat4_identity(); }
    return [vec4<f32> { f[0], f[1], f[2], f[3] },
            vec4<f32> { f[4], f[5], f[6], f[7] },
            vec4<f32> { f[8], f[9], f[10], f[11] },
            vec4<f32> { f[12], f[13], f[14], f[15] }];
}

/// stdlib mat's float4x4 -> flat column-major 16 floats.
/// Example:
///     let m = assets::mat4_identity();
///     var f = assets::mat4_flat(m);
fn mat4_flat(m: vec4<f32>[4]) -> f32[16] {
    return [m[0].x, m[0].y, m[0].z, m[0].w,
            m[1].x, m[1].y, m[1].z, m[1].w,
            m[2].x, m[2].y, m[2].z, m[2].w,
            m[3].x, m[3].y, m[3].z, m[3].w];
}

/// One scene draw (ADR-04): a primitive instance under a node. mesh is
/// the GPU handle (0 = upload failed — the draw still counts, so the
/// list length == the scene's primitive-instance count); transform is
/// the node's world matrix, column-major (std mat layout — M1-T7's
/// vertex stage consumes it as-is).
struct SceneDraw {
    mesh:      u64,
    material:  i32,    // glTF material index (-1 = none)
    node:      i32,    // scene node the instance hangs under
    skin:      i32,    // the node's skin (-1 = none; M2 skinning)
    transform: f32[16],
}

/// Stack entry for the iterative walk (ADR-04: no recursion — deep node
/// graphs must not blow the Goose stack).
struct WalkEntry {
    node:  i32,
    world: vec4<f32>[4],
}

/// Cap on one gltf_scene_draws call: a malformed file with a cycle in
/// the node graph terminates instead of growing forever.
const MAX_SCENE_DRAWS: i64 = 4096;

/// Walk a scene into its draw list (ADR-04): one entry per primitive
/// instance, pre-order, children in glTF order; world transforms
/// accumulate parent*local (mat::mul, column vectors). Each distinct
/// (mesh, prim) uploads once per call; a failed upload logs and yields
/// handle 0, but the draw still appears (count invariant). Empty for an
/// invalid scene. Uploads are async — mesh_wait each handle before use.
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     var d = render::init(false, "");
///     var draws = assets::gltf_scene_draws(doc, 0, d.handle);
fn gltf_scene_draws(doc: GltfDoc, scene: i32, device: u64) -> SceneDraw[>..] {
    var out: SceneDraw[>..] = [];
    if doc.handle == 0 { return out; }
    if scene < 0 || scene >= gltf_scene_count(doc) { return out; }
    var up_m:  i32[>..]        = []; // dedup: uploaded (mesh, prim) pairs
    var up_p:  i32[>..]        = [];
    var up_h:  u64[>..]        = [];
    var stack: WalkEntry[>..<] = [];
    var r = gltf_scene_root_count(doc, scene) - 1;
    while r >= 0 {
        let root = gltf_scene_root(doc, scene, r);
        // world(node) = world(parent) * local(node); roots have no
        // parent, so their world starts at their own local transform.
        stack.push(WalkEntry { node: root,
                               world: mat4_of(gltf_node_transform(doc, root)) });
        r -= 1;
    }
    while stack.len > 0 && out.len < MAX_SCENE_DRAWS {
        let e = stack.pop();
        let nm = gltf_node_mesh(doc, e.node);
        if nm >= 0 {
            var p: i32 = 0;
            while p < gltf_prim_count(doc, nm) {
                var d = 0;
                var h: u64 = 0;
                while d < up_m.len {
                    if up_m[d] == nm && up_p[d] == p { h = up_h[d]; break; }
                    d += 1;
                }
                if d == up_m.len {
                    // not uploaded yet: convert + upload once per pair
                    let gm = gltf_prim_to_gpu(doc, nm, p, device);
                    h = gm.handle;
                    if h == 0 {
                        var msg: u8[>..] = [];
                        format(msg, "mesh upload failed (mesh ", nm,
                               ", prim ", p, "): ", last_error());
                        registry_log(engine::LOG_ERROR, msg);
                    }
                    up_m.push(nm); up_p.push(p); up_h.push(h);
                }
                out.push(SceneDraw {
                    mesh:      h,
                    material:  gltf_prim_material(doc, nm, p),
                    node:      e.node,
                    skin:      gltf_node_skin(doc, e.node),
                    transform: mat4_flat(e.world),
                });
                p += 1;
            }
        }
        // children, reversed: the LIFO stack yields pre-order DFS in
        // glTF child order
        var c = gltf_node_child_count(doc, e.node) - 1;
        while c >= 0 {
            let child = gltf_node_child(doc, e.node, c);
            // mul(parent, local): column-vector product — local applies
            // first (mat's names come into scope via `import mat`).
            stack.push(WalkEntry {
                node:  child,
                world: mul(e.world, mat4_of(gltf_node_transform(doc, child))),
            });
            c -= 1;
        }
    }
    return out;
}

// === materials (M1-T6, R-ASSET-7, ADR-05) =======================================
//
// The engine Material = the reflected parameter block + texture slots +
// variant. The block layout is NOT hand-computed (DESIGN §6.3 rule 1):
// render_bindings reflects it from shaders/passes/material.slang
// (declaration-only, -no-codegen), and the flat f32[16] mirror below
// writes fields at the generated offsets. mat_check_layout pins the
// layout with const asserts — regenerating with a changed block fails
// the build instead of corrupting uploads silently.
//
// Texture slots carry glTF image indices (the shim's packed
// (slot << 32) | image entries); the .mat sidecar stores the same
// indices — they refer to the images of the .glb the material was
// imported from (ADR-05). Registry/upload wiring for those images is
// M1-T7+.

/// Texture slot assignments: glTF image indices, -1 = slot empty.
struct MaterialTex {
    base_color:  i32,
    metal_rough: i32,
    normal:      i32,
    occlusion:   i32,
    emissive:    i32,
}

/// One engine material (R-ASSET-7 data side). `params` is the flat
/// std140 block (MATERIAL_DEFAULT_MATERIAL_UNIFORMS_SIZE bytes = 16 floats),
/// written/read at the MAT_F_* float indices; M1-T7 uploads it as the
/// PBR uniform block. `variant` is the shader permutation id.
struct Material {
    params:  f32[16],
    tex:     MaterialTex,
    variant: i32,
}

// Float indices of the block fields: the generated byte offsets / 4
// (every reflected std140 offset is a multiple of 4).
const MAT_F_BASE_COLOR:  i64 = render_bindings::MATERIAL_DEFAULT_MATERIAL_BASE_COLOR_OFFSET / 4;
const MAT_F_METAL_ROUGH: i64 = render_bindings::MATERIAL_DEFAULT_MATERIAL_METAL_ROUGH_OFFSET / 4;
const MAT_F_EMISSIVE:    i64 = render_bindings::MATERIAL_DEFAULT_MATERIAL_EMISSIVE_OFFSET / 4;
const MAT_F_TILING:      i64 = render_bindings::MATERIAL_DEFAULT_MATERIAL_TILING_OFFSET / 4;
const MAT_F_OFFSET:      i64 = render_bindings::MATERIAL_DEFAULT_MATERIAL_OFFSET_OFFSET / 4;
const MAT_BLOCK_FLOATS:  i64 = render_bindings::MATERIAL_DEFAULT_MATERIAL_UNIFORMS_SIZE / 4;

/// Compile-time layout gate (PLAN M1-T6's "compile-time assert"): the
/// flat mirror and the .mat schema assume exactly this std140 layout.
/// If material.slang changes and the tables are regenerated, these
/// reject the build. Called from every entry point that touches params.
/// Example:
///     assets::mat_check_layout();
fn mat_check_layout() {
    const assert render_bindings::MATERIAL_DEFAULT_MATERIAL_UNIFORMS_SIZE == 64,
        "material block is not 64 bytes — update Material.params + the .mat schema";
    const assert render_bindings::MATERIAL_DEFAULT_MATERIAL_BASE_COLOR_OFFSET == 0,
        "base_color moved — update the flat block mirror";
    const assert render_bindings::MATERIAL_DEFAULT_MATERIAL_METAL_ROUGH_OFFSET == 16,
        "metal_rough moved — update the flat block mirror";
    const assert render_bindings::MATERIAL_DEFAULT_MATERIAL_EMISSIVE_OFFSET == 32,
        "emissive moved — update the flat block mirror";
    const assert render_bindings::MATERIAL_DEFAULT_MATERIAL_TILING_OFFSET == 48,
        "tiling moved — update the flat block mirror";
    const assert render_bindings::MATERIAL_DEFAULT_MATERIAL_OFFSET_OFFSET == 56,
        "offset moved — update the flat block mirror";
}

/// The default material (PLAN M1-T6: untextured prims — SceneDraw
/// material -1) = the glTF defaults for a missing pbrMetallicRoughness:
/// base (1,1,1,1), metallic 1, roughness 1, emissive 0, identity
/// tiling/offset, no textures, variant 0.
/// Example:
///     var m = assets::material_default();
fn material_default() -> Material {
    mat_check_layout();
    var m = default<Material>();
    m.params[MAT_F_BASE_COLOR + 0] = 1.0;
    m.params[MAT_F_BASE_COLOR + 1] = 1.0;
    m.params[MAT_F_BASE_COLOR + 2] = 1.0;
    m.params[MAT_F_BASE_COLOR + 3] = 1.0;
    m.params[MAT_F_METAL_ROUGH + 0] = 1.0; // metallicFactor
    m.params[MAT_F_METAL_ROUGH + 1] = 1.0; // roughnessFactor
    m.params[MAT_F_TILING + 0] = 1.0;
    m.params[MAT_F_TILING + 1] = 1.0;
    m.tex = MaterialTex {
        base_color: -1, metal_rough: -1, normal: -1,
        occlusion:  -1, emissive: -1,
    };
    // emissive + offset stay zero; variant 0.
    return m;
}

/// Map one glTF material 1:1 (R-ASSET-7): the shim's metallic-roughness
/// factors into the block, packed texture slots into MaterialTex.
/// tiling/offset stay identity — the shim does not read
/// KHR_texture_transform (v1.1). Invalid doc/index: the default
/// material + false (reason logged).
/// Example:
///     var doc = assets::gltf_load("models/prop.glb");
///     let m, ok = assets::gltf_material(doc, 0);
fn gltf_material(doc: GltfDoc, i: i32) -> Material, bool {
    mat_check_layout();
    var m = material_default();
    if i < 0 || i >= gltf_material_count(doc) {
        registry_log(engine::LOG_ERROR,
                     str("gltf material ", i, ": out of range"));
        return m, false;
    }
    var pbr = gltf_material_pbr(doc, i);
    if pbr.len != 9 {
        registry_log(engine::LOG_ERROR,
                     str("gltf material ", i, ": pbr copy failed"));
        return m, false;
    }
    m.params[MAT_F_BASE_COLOR + 0] = pbr[0];
    m.params[MAT_F_BASE_COLOR + 1] = pbr[1];
    m.params[MAT_F_BASE_COLOR + 2] = pbr[2];
    m.params[MAT_F_BASE_COLOR + 3] = pbr[3];
    m.params[MAT_F_METAL_ROUGH + 0] = pbr[4];
    m.params[MAT_F_METAL_ROUGH + 1] = pbr[5];
    m.params[MAT_F_EMISSIVE + 0] = pbr[6];
    m.params[MAT_F_EMISSIVE + 1] = pbr[7];
    m.params[MAT_F_EMISSIVE + 2] = pbr[8];
    var n = gltf_material_tex_count(doc, i);
    var k: i32 = 0;
    while k < n {
        let packed = gltf_material_tex(doc, i, k);
        if packed >= 0 {
            let slot = (packed >> 32) as i32;
            let image = (packed & 0xFFFF_FFFF) as i32;
            if slot == TEX_BASE_COLOR { m.tex.base_color = image; }
            else if slot == TEX_METALLIC_ROUGH { m.tex.metal_rough = image; }
            else if slot == TEX_NORMAL { m.tex.normal = image; }
            else if slot == TEX_OCCLUSION { m.tex.occlusion = image; }
            else if slot == TEX_EMISSIVE { m.tex.emissive = image; }
        }
        k += 1;
    }
    return m, true;
}

// --- .mat sidecar I/O (R-ASSET-7) ------------------------------------------------
//
// JSON: parameter values keyed by the reflected field names, texture
// slot assignments + variant alongside. Save is deterministic (fixed
// key order, Goose's round-trip float text) — save -> load is stable
// for tests and diffs. Load is strict: every field required, arrays
// exactly their component counts, integers in range — a half-loaded
// material is worse than a failed one (false + default + logged reason).

// private: mat_save_text's float-array serializer.
/// One params field: "key": [f32; n] written from the block at float
/// index `at` (comma = trailing comma; the last field omits it).
fn mat_put_arr(out: u8[>..]&, key: const u8[:], vals: f32[:], at: i64,
               n: i64, comma: bool) {
    format(out, "    \"", key, "\": [");
    var i: i64 = 0;
    while i < n {
        if i > 0 { out.append(", "); }
        format(out, vals[at + i]);
        i += 1;
    }
    format(out, "]");
    if comma { out.append(","); }
    out.append("\n");
}

// private: mat_save_text's int-slot serializer.
/// One texture slot: "key": integer.
fn mat_put_slot(out: u8[>..]&, key: const u8[:], v: i32, comma: bool) {
    format(out, "    \"", key, "\": ", v);
    if comma { out.append(","); }
    out.append("\n");
}

/// Serialize a material to .mat JSON text.
/// Example:
///     var m = assets::material_default();
///     var text = assets::mat_save_text(m);
fn mat_save_text(m: Material) -> u8[>..] {
    mat_check_layout();
    var out: u8[>..] = [];
    format(out, "{\n  \"params\": {\n");
    mat_put_arr(out, "base_color", m.params, MAT_F_BASE_COLOR, 4, true);
    mat_put_arr(out, "metal_rough", m.params, MAT_F_METAL_ROUGH, 2, true);
    mat_put_arr(out, "emissive", m.params, MAT_F_EMISSIVE, 3, true);
    mat_put_arr(out, "tiling", m.params, MAT_F_TILING, 2, true);
    mat_put_arr(out, "offset", m.params, MAT_F_OFFSET, 2, false);
    format(out, "  },\n  \"textures\": {\n");
    mat_put_slot(out, "base_color", m.tex.base_color, true);
    mat_put_slot(out, "metal_rough", m.tex.metal_rough, true);
    mat_put_slot(out, "normal", m.tex.normal, true);
    mat_put_slot(out, "occlusion", m.tex.occlusion, true);
    mat_put_slot(out, "emissive", m.tex.emissive, false);
    format(out, "  },\n  \"variant\": ", m.variant, "\n}\n");
    return out;
}

// private: mat_load_text's float-array reader.
/// One params field back: the node must be an array of exactly n
/// numbers, written into the block at float index `at`.
fn mat_read_arr(node: json::Node?, m: Material&, at: i64, n: i64) -> bool {
    guard node else { return false; }
    var got: i64 = 0;
    var bad = false;
    json::each(node) { item =>
        let v, ok = json::as_f64(item);
        if !ok { bad = true; }
        else if got < n { m.params[at + got] = v as f32; }
        got += 1;
    };
    return got == n && !bad;
}

// private: mat_load_text's int-slot reader.
/// One integer slot: an integer that fits i32 (variant, texture slots).
fn mat_read_i32(node: json::Node?) -> i32, bool {
    let v, ok = json::as_i64(node);
    if !ok || v < -2_147_483_648 || v > 2_147_483_647 { return 0, false; }
    return v as i32, true;
}

// private: mat_load_text's unknown-key warner.
/// M6-T8 (R-ASSET-7 robustness): warn about keys the schema does not
/// know. The strict parser reads the fields it knows and ignores the
/// rest — but a silent drop hides typos and files written by a newer
/// schema, so every unrecognized key gets a LOG_WARN (the load still
/// succeeds on the known subset: an old editor reads a newer .mat's
/// known fields instead of refusing the file). `k0..k4` are the
/// section's known keys; sections with fewer keys repeat the last one
/// (the duplicate comparisons are harmless).
fn mat_warn_unknown(obj: json::Node&, section: const u8[:],
                    k0: const u8[:], k1: const u8[:], k2: const u8[:],
                    k3: const u8[:], k4: const u8[:]) {
    json::each(obj) { item =>
        if item.key != k0 && item.key != k1 && item.key != k2
                && item.key != k3 && item.key != k4 {
            registry_log(engine::LOG_WARN,
                         str("mat: unknown \"", section, "\" key \"",
                             item.key, "\" ignored"));
        }
    };
}

/// Parse .mat JSON text (strict — see the section header).
/// Example:
///     let m, ok = assets::mat_load_text("{}");
fn mat_load_text(text: const u8[:]) -> Material, bool {
    mat_check_layout();
    var doc:     json::Node[>..] = [];
    var decoded: u8[>..]         = [];
    let root, err = json::parse(text, doc, decoded);
    guard root else {
        registry_log(engine::LOG_ERROR, str("mat: ", err));
        return material_default(), false;
    }
    mat_warn_unknown(root, "root", "params", "textures", "variant",
                     "variant", "variant");
    var m = material_default();
    let params = json::member(root, "params");
    guard params else {
        registry_log(engine::LOG_ERROR, "mat: no \"params\" object");
        return material_default(), false;
    }
    mat_warn_unknown(params, "params", "base_color", "metal_rough",
                     "emissive", "tiling", "offset");
    if !mat_read_arr(json::member(params, "base_color"), m, MAT_F_BASE_COLOR, 4)
        || !mat_read_arr(json::member(params, "metal_rough"), m, MAT_F_METAL_ROUGH, 2)
        || !mat_read_arr(json::member(params, "emissive"), m, MAT_F_EMISSIVE, 3)
        || !mat_read_arr(json::member(params, "tiling"), m, MAT_F_TILING, 2)
        || !mat_read_arr(json::member(params, "offset"), m, MAT_F_OFFSET, 2) {
        registry_log(engine::LOG_ERROR,
                     "mat: params fields missing, short, or malformed");
        return material_default(), false;
    }
    let tex = json::member(root, "textures");
    guard tex else {
        registry_log(engine::LOG_ERROR, "mat: no \"textures\" object");
        return material_default(), false;
    }
    mat_warn_unknown(tex, "textures", "base_color", "metal_rough",
                     "normal", "occlusion", "emissive");
    let tbc, tbcok = mat_read_i32(json::member(tex, "base_color"));
    let tmr, tmrok = mat_read_i32(json::member(tex, "metal_rough"));
    let tno, tnook = mat_read_i32(json::member(tex, "normal"));
    let toc, tocek = mat_read_i32(json::member(tex, "occlusion"));
    let tem, temok = mat_read_i32(json::member(tex, "emissive"));
    if !(tbcok && tmrok && tnook && tocek && temok) {
        registry_log(engine::LOG_ERROR,
                     "mat: texture slots missing or malformed");
        return material_default(), false;
    }
    m.tex = MaterialTex {
        base_color: tbc, metal_rough: tmr, normal: tno,
        occlusion:  toc, emissive: tem,
    };
    let v, vok = mat_read_i32(json::member(root, "variant"));
    if !vok {
        registry_log(engine::LOG_ERROR, "mat: missing or malformed \"variant\"");
        return material_default(), false;
    }
    m.variant = v;
    return m, true;
}

/// Load a .mat file; false + default + logged reason on any failure.
/// Example:
///     let m, ok = assets::mat_load_file("materials/prop.mat");
fn mat_load_file(path: const u8[:]) -> Material, bool {
    var text: u8[>..] = [];
    if !read_file(path, text) {
        registry_log(engine::LOG_ERROR, str("mat: unreadable: ", path));
        return material_default(), false;
    }
    return mat_load_text(text);
}

/// Save a .mat file (atomic write — a sidecar must never be half-written).
/// Example:
///     var m = assets::material_default();
///     let ok = assets::mat_save_file("out.mat", m);
fn mat_save_file(path: const u8[:], m: Material) -> bool {
    let text = mat_save_text(m);
    if !write_file_atomic(path, text) {
        registry_log(engine::LOG_ERROR, str("mat: unwritable: ", path));
        return false;
    }
    return true;
}

// === asset registry (M1-T4, R-ASSET-4) =========================================
//
// path -> AssetRef {kind, handle, GPU slot, refcount, content hash}:
// load once, share everywhere; unload when the last reference goes.
// Pure Goose over the M1-T2/T3 shims (DESIGN §3 principle 1: engine
// logic lives in Goose). The registry owns everything an asset costs:
// the CPU handle it loaded (gltf doc / image) and the GPU texture slot
// uploaded through it, so one registry_unload at refcount 0 frees all
// of it (R-ASSET-4: manual unload now; the future scene-unload hook
// just calls registry_unload per asset).
//
// Typed getters: registry_gltf hands back the GltfDoc whose mesh /
// material / animation queries (gltf_mesh_count, gltf_material_pbr,
// gltf_anim_chan_count, ...) are the typed sub-asset accessors — M1-T5
// builds GPU meshes from exactly that pair. registry_image /
// registry_texture cover the texture kind.
//
// Keys are inline u8[..256]: the dictionary copies keys by value (no
// dangling slices into caller text), 255 bytes + NUL headroom; longer
// or empty paths are rejected with a logged error. The content hash is
// FNV-1a 64 over the file bytes — the baseline watch/re-import
// compares against (R-ASSET-6, M2).

extern fn eng_gltf_live_count() -> i32 = "eng_gltf_live_count";
extern fn eng_assets_live_count() -> i32 = "eng_assets_live_count";
extern fn eng_render_texture_live_count() -> i32 = "eng_render_texture_live_count";

/// Asset kinds (AssetRef.kind).
const KIND_NONE:    i32 = 0;
const KIND_GLTF:    i32 = 1;
const KIND_TEXTURE: i32 = 2;

/// One registry entry. `handle` = the CPU handle loaded (gltf doc or
/// image; 0 = none), `tex` = the entry's GPU texture slot (handle 0 =
/// not uploaded), `hash` = FNV-1a over the file bytes at load time.
struct AssetRef {
    kind:     i32,
    handle:   u64,
    tex:      Texture,
    refcount: i32,
    hash:     u64,
}

var g_registry = dictionary<u8[..256], AssetRef> {};

/// Path -> dictionary key. Empty arrays are invalid (the guard); the
/// implicit u8[:] -> u8[..256] conversion zero-pads, so equal paths
/// hash and compare equal (verified against the stdlib dictionary).
/// Example:
///     var k = assets::registry_key("models/prop.glb");
fn registry_key(path: const u8[:]) -> u8[..256] {
    guard path.len > 0 && path.len <= 255 else { return []; }
    return path;
}

// private: the path helpers: extension test.
fn has_ext(path: const u8[:], ext: const u8[:]) -> bool {
    if path.len < ext.len { return false; }
    let off = path.len - ext.len;
    for i in 0..ext.len {
        var a = path[off + i];
        var b = ext[i];
        if a >= 65 && a <= 90 { a += 32; } // ASCII lower-case fold
        if b >= 65 && b <= 90 { b += 32; }
        if a != b { return false; }
    }
    return true;
}

// private: the registry gltf-extension test.
fn is_gltf_path(path: const u8[:]) -> bool {
    return has_ext(path, ".glb") || has_ext(path, ".gltf");
}

// private: the registry image-extension test.
fn is_image_path(path: const u8[:]) -> bool {
    return has_ext(path, ".png") || has_ext(path, ".jpg")
        || has_ext(path, ".jpeg") || has_ext(path, ".bmp")
        || has_ext(path, ".tga");
}

/// FNV-1a 64 over the file bytes; (0, false) when unreadable.
/// Example:
///     let h, ok = assets::file_hash("models/prop.glb");
fn file_hash(path: const u8[:]) -> u64, bool {
    var buf: u8[>..] = [];
    if !read_file(path, buf) { return 0, false; }
    var h: u64 = 0xcbf29ce484222325;
    for i in 0..buf.len {
        h = h ^ buf[i];
        h = h * 1099511628211;
    }
    return h, true;
}

/// The file's last-modified time in nanoseconds since the epoch
/// (-1 when stat fails — missing file included). The editor's
/// mtime-poll re-import (M6-T7, R-ASSET-6) watches it: a changed
/// mtime triggers the file_hash compare + reload, so a touch without
/// a content change costs one stat, not one re-import.
/// Example:
///     let t = assets::file_mtime("models/prop.glb");
fn file_mtime(path: const u8[:]) -> i64 {
    return eng_fs_mtime(path);
}

/// The file's size in bytes (-1 when stat fails — missing file
/// included). The browser watch's second change signal (M7-T6, Windows
/// sign-off): ReFS drops the mtime update on rapid successive
/// overwrites, but the size update is synchronous, so a size-changing
/// rewrite is never missed. Example:
///     let n = assets::file_size("models/prop.glb");
fn file_size(path: const u8[:]) -> i64 {
    return eng_fs_size(path);
}

// private: the registry log emitter.
fn registry_log(level: i32, msg: const u8[:]) {
    engine::log(msg, level, "assets");
}

/// Load (or re-reference) `path`. true = the entry exists afterwards
/// (refcount++ on an already-loaded path — same handle, one slot);
/// false = nothing loaded and the reason is logged: unreadable file,
/// unsupported extension, or a failed decode/parse.
/// Example:
///     let ok = assets::registry_load("models/prop.glb");
fn registry_load(path: const u8[:]) -> bool {
    var key = registry_key(path);
    if key.len == 0 {
        registry_log(engine::LOG_ERROR,
                     "asset path empty or longer than 255 bytes");
        return false;
    }
    if g_registry.contains(key) {
        g_registry.update(key, AssetRef { KIND_NONE, 0, Texture { 0, 0, 0, 0, 0 }, 0, 0 }) {
            it.refcount += 1;
        }
        return true;
    }
    var h, ok = file_hash(path);
    if !ok {
        var msg: u8[>..] = [];
        format(msg, "asset not found or unreadable: ", path);
        registry_log(engine::LOG_ERROR, msg);
        return false;
    }
    if is_gltf_path(path) {
        let doc = eng_gltf_load(path);
        if doc == 0 {
            var msg: u8[>..] = [];
            format(msg, "gltf load failed: ", path, " (", last_error(), ")");
            registry_log(engine::LOG_ERROR, msg);
            return false;
        }
        g_registry.insert(key, AssetRef { KIND_GLTF, doc, Texture { 0, 0, 0, 0, 0 }, 1, h });
        return true;
    }
    if is_image_path(path) {
        let ih = eng_image_load(path);
        if ih == 0 {
            var msg: u8[>..] = [];
            format(msg, "image load failed: ", path, " (", last_error(), ")");
            registry_log(engine::LOG_ERROR, msg);
            return false;
        }
        g_registry.insert(key, AssetRef { KIND_TEXTURE, ih, Texture { 0, 0, 0, 0, 0 }, 1, h });
        return true;
    }
    var msg: u8[>..] = [];
    format(msg, "unsupported asset type: ", path);
    registry_log(engine::LOG_ERROR, msg);
    return false;
}

/// Drop one reference. true = a reference was dropped (the entry may
/// still be loaded); false = the path was not loaded (logged). At
/// refcount 0 the entry is destroyed — GPU texture slot, then CPU
/// handle — and removed from the registry.
/// Example:
///     let ok = assets::registry_unload("models/prop.glb");
fn registry_unload(path: const u8[:]) -> bool {
    var key = registry_key(path);
    if key.len == 0 || !g_registry.contains(key) {
        var msg: u8[>..] = [];
        format(msg, "unload: asset not loaded: ", path);
        registry_log(engine::LOG_WARN, msg);
        return false;
    }
    var rc:   i32     = 0;
    var kind: i32     = KIND_NONE;
    var h:    u64     = 0;
    var tex:  Texture = Texture { 0, 0, 0, 0, 0 };
    g_registry.update(key, AssetRef { KIND_NONE, 0, Texture { 0, 0, 0, 0, 0 }, 0, 0 }) {
        if it.refcount > 0 { it.refcount -= 1; }
        rc = it.refcount;
        kind = it.kind;
        h = it.handle;
        tex = it.tex;
    }
    if rc <= 0 {
        if kind == KIND_TEXTURE { texture_destroy(tex); }
        if kind == KIND_GLTF { eng_gltf_destroy(h); }
        if kind == KIND_TEXTURE { eng_image_destroy(h); }
        g_registry.remove(key);
    }
    return true;
}

/// Distinct loaded assets (diagnostics: editor asset browser, tests).
/// Example:
///     let n = assets::registry_count();
fn registry_count() -> i32 { return g_registry.count as i32; }

/// The registered kind of `path` (KIND_GLTF / KIND_TEXTURE);
/// KIND_NONE = not registered.
/// Example:
///     let k = assets::registry_kind("models/prop.glb");
fn registry_kind(path: const u8[:]) -> i32 {
    var key = registry_key(path);
    if key.len == 0 { return KIND_NONE; }
    let r = g_registry.get(key);
    if r != null { return r.kind; }
    return KIND_NONE;
}

/// Reference count (0 = not loaded).
/// Example:
///     let n = assets::registry_refcount("models/prop.glb");
fn registry_refcount(path: const u8[:]) -> i32 {
    var key = registry_key(path);
    if key.len == 0 { return 0; }
    let r = g_registry.get(key);
    if r != null { return r.refcount; }
    return 0;
}

/// Content hash from load time (0 = not loaded).
/// Example:
///     let h = assets::registry_hash("models/prop.glb");
fn registry_hash(path: const u8[:]) -> u64 {
    var key = registry_key(path);
    if key.len == 0 { return 0; }
    let r = g_registry.get(key);
    if r != null { return r.hash; }
    return 0;
}

/// The glTF doc for a loaded .glb/.gltf path (handle 0 = not loaded or
/// wrong kind). Mesh/material/animation queries hang off the doc.
/// Example:
///     var doc = assets::registry_gltf("models/prop.glb");
fn registry_gltf(path: const u8[:]) -> GltfDoc {
    var key = registry_key(path);
    if key.len == 0 { return GltfDoc { 0 }; }
    let r = g_registry.get(key);
    if r != null && r.kind == KIND_GLTF { return GltfDoc { r.handle }; }
    return GltfDoc { 0 };
}

/// The decoded image for a loaded texture path (handle 0 = not loaded
/// or wrong kind).
/// Example:
///     var img = assets::registry_image("textures/sky.png");
fn registry_image(path: const u8[:]) -> Image {
    var key = registry_key(path);
    if key.len == 0 { return Image { 0, 0, 0 }; }
    let r = g_registry.get(key);
    if r != null && r.kind == KIND_TEXTURE && r.handle != 0 {
        return Image { r.handle, eng_image_width(r.handle), eng_image_height(r.handle) };
    }
    return Image { 0, 0, 0 };
}

/// The entry's GPU texture slot (handle 0 = not uploaded).
/// Example:
///     var tex = assets::registry_texture("textures/sky.png");
fn registry_texture(path: const u8[:]) -> Texture {
    var key = registry_key(path);
    if key.len == 0 { return Texture { 0, 0, 0, 0, 0 }; }
    let r = g_registry.get(key);
    if r != null { return r.tex; }
    return Texture { 0, 0, 0, 0, 0 };
}

/// Upload the entry's image through `device` (R-ASSET-3) and own the
/// GPU slot: the first upload stores it, later calls hand back the same
/// handle (load once, share — R-ASSET-4), and registry_unload at
/// refcount 0 destroys it. Empty Texture when the path is not loaded,
/// is not a texture, or the upload failed (logged).
/// Example:
///     var d = render::init(false, "");
///     var tex = assets::registry_upload("textures/sky.png", d.handle, false, false);
fn registry_upload(path: const u8[:], device: u64, srgb: bool, want_mips: bool) -> Texture {
    var key = registry_key(path);
    if key.len == 0 || !g_registry.contains(key) {
        var msg: u8[>..] = [];
        format(msg, "upload: asset not loaded: ", path);
        registry_log(engine::LOG_ERROR, msg);
        return Texture { 0, 0, 0, 0, 0 };
    }
    let have = g_registry.get(key);
    if have != null && have.kind != KIND_TEXTURE {
        var msg: u8[>..] = [];
        format(msg, "upload: asset is not a texture: ", path);
        registry_log(engine::LOG_ERROR, msg);
        return Texture { 0, 0, 0, 0, 0 };
    }
    if have != null && have.tex.handle != 0 { return have.tex; }
    let tex = texture_upload(device, registry_image(path), srgb, want_mips);
    if tex.handle != 0 {
        g_registry.update(key, AssetRef { KIND_NONE, 0, Texture { 0, 0, 0, 0, 0 }, 0, 0 }) {
            it.tex = tex;
        }
    } else {
        var msg: u8[>..] = [];
        format(msg, "texture upload failed: ", path, " (", last_error(), ")");
        registry_log(engine::LOG_ERROR, msg);
    }
    return tex;
}

/// Live glTF doc slots in use (shim diagnostic; the registry keeps the
/// table at exactly the loaded gltf count).
/// Example:
///     let n = assets::gltf_live_count();
fn gltf_live_count() -> i32 { return eng_gltf_live_count(); }
/// Live image + mip-chain slots in use (one shared table — eng_assets).
/// Example:
///     let n = assets::image_live_count();
fn image_live_count() -> i32 { return eng_assets_live_count(); }
/// Live GPU texture slots in use (eng_render's table).
/// Example:
///     let n = assets::texture_live_count();
fn texture_live_count() -> i32 { return eng_render_texture_live_count(); }
/// Live GPU mesh slots in use (eng_render's table).
/// Example:
///     let n = assets::mesh_live_count();
fn mesh_live_count() -> i32 { return eng_render_mesh_live_count(); }
