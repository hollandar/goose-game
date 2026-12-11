// assets — asset registry (path → handle, refcount, content hash),
// glTF import, texture import & upload, material assets (.mat),
// watch/re-import.
// REQUIREMENTS R-ASSET-*; DESIGN.md §3/§11. M1-T2: texture import &
// upload — image decode (eng_assets: stb → RGBA8 + mip chains), GPU
// upload through eng_render's staging ring + fence (R-ASSET-3), sampler
// creation. Registry/refcount + glTF + materials come with M1-T3/T4.
namespace assets;

import std;

/// Module name, for import verification and diagnostics.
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

extern fn eng_last_error_into(out: u8[:]) -> i64 = "eng_last_error_into";

// The shim's last error message (physics error_into pattern: C copies up
// to the buffer's length, returns the full length).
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
    width: i32,
    height: i32,
}

/// A mip chain (handle 0 = generation failed): level 0 is a copy of the
/// source, each next level the 2x2 box-filter average (truncated).
struct Mips {
    handle: u64,
    count: i32,  // floor(log2(max(w, h))) + 1
    total: i64,  // bytes of the whole chain (levels concatenated)
}

/// Load an image file as RGBA8 (PNG/JPEG/... — whatever stb decodes).
fn image_load(path: const u8[:]) -> Image {
    let h = eng_image_load(path);
    if h == 0 { return Image { 0, 0, 0 }; }
    return Image { h, eng_image_width(h), eng_image_height(h) };
}

/// Same from memory (embed_file data) — identical decode, so pixels and
/// hash match the path-loaded image for the same bytes.
fn image_load_mem(data: const u8[:]) -> Image {
    let h = eng_image_load_mem(data);
    if h == 0 { return Image { 0, 0, 0 }; }
    return Image { h, eng_image_width(h), eng_image_height(h) };
}

/// The RGBA8 pixels (width*height*4 bytes; empty on a failed image).
fn image_pixels(img: Image) -> u8[>..] {
    var out: u8[>..] = [];
    if img.handle == 0 { return out; }
    out.resize(img.width * img.height * 4, 0);
    let n = eng_image_copy(img.handle, out);
    if n != out.len { out.resize(0, 0); }
    return out;
}

/// FNV-1a 64 hash over the RGBA8 bytes (deterministic: stb is vendored).
fn image_hash(img: Image) -> u64 {
    if img.handle == 0 { return 0; }
    return eng_image_hash(img.handle);
}

/// Destroy an image — or a mip chain (they share the handle table).
fn image_destroy(img: Image) {
    if img.handle != 0 { eng_image_destroy(img.handle); }
}

/// Build the full mip chain for `img` (box filter, edges clamp, division
/// truncates — see eng_assets.h). count == 1 for a 1x1 image.
fn image_mips(img: Image) -> Mips {
    if img.handle == 0 { return Mips { 0, 0, 0 }; }
    let h = eng_image_gen_mips(img.handle);
    if h == 0 { return Mips { 0, 0, 0 }; }
    return Mips { h, eng_image_mip_count(h), eng_image_mip_total(h) };
}

fn mips_destroy(m: Mips) {
    if m.handle != 0 { eng_image_destroy(m.handle); }
}

/// One level's RGBA8 bytes (empty on a failed chain/level).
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
extern fn eng_render_texture_wait(texture: u64) -> i32 = "eng_render_texture_wait";
extern fn eng_render_texture_fence_done(texture: u64) -> i32 = "eng_render_texture_fence_done";
extern fn eng_render_texture_readback(texture: u64, level: i32, out: u8[:]) -> i32 = "eng_render_texture_readback";
extern fn eng_render_texture_destroy(texture: u64) = "eng_render_texture_destroy";
extern fn eng_render_sampler_create(device: u64, min_filter: i32, mag_filter: i32, wrap_u: i32, wrap_v: i32, aniso: i32) -> u64 = "eng_render_sampler_create";
extern fn eng_render_sampler_aniso_max(device: u64) -> i32 = "eng_render_sampler_aniso_max";
extern fn eng_render_sampler_destroy(sampler: u64) = "eng_render_sampler_destroy";

/// Sampler filter constants (mirror eng_render.h's ENG_TEX_*).
const FILTER_NEAREST: i32 = 0;
const FILTER_LINEAR: i32 = 1;
/// Sampler wrap-mode constants.
const WRAP_REPEAT: i32 = 0;
const WRAP_MIRRORED_REPEAT: i32 = 1;
const WRAP_CLAMP_TO_EDGE: i32 = 2;

/// An uploaded GPU texture (handle 0 = upload failed; last_error() has
/// the reason). Carries its geometry so readback can size itself. Wait
/// with texture_wait() before first use.
struct Texture {
    handle: u64,
    width: i32,
    height: i32,
    mip_levels: i32,
}

/// Decode → (optional) mip chain → GPU upload. `srgb` picks the SRGB
/// VkFormat for albedo (hardware decodes on sample) vs UNORM for data
/// maps (R-ASSET-2); `want_mips` generates the full chain first. The
/// upload is submitted on the staging ring and returns without waiting —
/// call texture_wait() before sampling/reading back/destroying.
fn texture_upload(device: u64, img: Image, srgb: bool, want_mips: bool) -> Texture {
    if img.handle == 0 || img.width <= 0 || img.height <= 0 {
        return Texture { 0, 0, 0, 0 };
    }
    var chain: u8[>..] = [];
    var levels: i32 = 1;
    if want_mips {
        let m = image_mips(img);
        if m.handle == 0 { return Texture { 0, 0, 0, 0 }; }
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
        if !ok { return Texture { 0, 0, 0, 0 }; }
    } else {
        let nb = (img.width * img.height * 4) as i64;
        chain.resize(nb, 0);
        if eng_image_copy(img.handle, chain) != nb {
            return Texture { 0, 0, 0, 0 };
        }
    }
    return Texture {
        eng_render_texture_create(device, img.width, img.height,
                                  if srgb { 1 } else { 0 }, levels, chain),
        img.width, img.height, levels,
    };
}

/// Block until the upload fence signals (idempotent). true = done.
fn texture_wait(tex: Texture) -> bool {
    if tex.handle == 0 { return false; }
    return eng_render_texture_wait(tex.handle) == 0;
}

/// Non-blocking: true once the upload has been waited (false while the
/// fence may still be pending; invalid handles report false).
fn texture_fence_done(tex: Texture) -> bool {
    if tex.handle == 0 { return false; }
    return eng_render_texture_fence_done(tex.handle) == 1;
}

/// Copy one mip level (0 = full res) back to the host: the level's
/// w*h*4 bytes, empty on failure (bad handle/level or a Vulkan error).
/// Blocking one-shot path — test/debug, not per-frame.
fn texture_readback(tex: Texture, level: i32) -> u8[>..] {
    var out: u8[>..] = [];
    if tex.handle == 0 || level < 0 || level >= tex.mip_levels {
        return out;
    }
    var lw = tex.width >> level;
    if lw < 1 { lw = 1; }
    var lh = tex.height >> level;
    if lh < 1 { lh = 1; }
    let nb = (lw * lh * 4) as i64;
    out.resize(nb, 0);
    if eng_render_texture_readback(tex.handle, level, out) != 0 {
        out.resize(0, 0);
    }
    return out;
}

/// Destroy the texture (waits a pending upload first); safe on 0.
fn texture_destroy(tex: Texture) {
    if tex.handle != 0 { eng_render_texture_destroy(tex.handle); }
}

/// Create a sampler: filter/wrap from the constants above; aniso 1 =
/// off, > 1 = anisotropic up to that factor (sampler_aniso_max() gives
/// the device cap, 0 = unsupported). Handle 0 = failure.
fn sampler_create(device: u64, min: i32, mag: i32, wrap_u: i32, wrap_v: i32, aniso: i32) -> u64 {
    return eng_render_sampler_create(device, min, mag, wrap_u, wrap_v, aniso);
}

/// The device's max anisotropy factor (0 = samplerAnisotropy off).
fn sampler_aniso_max(device: u64) -> i32 {
    return eng_render_sampler_aniso_max(device);
}

fn sampler_destroy(sampler: u64) {
    if sampler != 0 { eng_render_sampler_destroy(sampler); }
}
