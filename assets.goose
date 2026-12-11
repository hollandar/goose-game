// assets — asset registry (path → handle, refcount, content hash),
// glTF import, texture import & upload, material assets (.mat),
// watch/re-import.
// REQUIREMENTS R-ASSET-*; DESIGN.md §3/§11. M1-T2: texture import &
// upload — image decode (eng_assets: stb → RGBA8 + mip chains), GPU
// upload through eng_render's staging ring + fence (R-ASSET-3), sampler
// creation. M1-T3: glTF import (eng_gltf: vendored cgltf → flat
// descriptors, R-ASSET-1). Registry/refcount + materials come with
// M1-T4; the node → draw strategy lands with M1-T5 (ADR-04).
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
const ATTR_POSITION: i32 = 0;
const ATTR_NORMAL: i32 = 1;
const ATTR_TANGENT: i32 = 2;

/// Animation channel target paths.
const PATH_TRANSLATION: i32 = 0;
const PATH_ROTATION: i32 = 1;
const PATH_SCALE: i32 = 2;
const PATH_WEIGHTS: i32 = 3;

/// Animation interpolation modes.
const INTERP_LINEAR: i32 = 0;
const INTERP_STEP: i32 = 1;
const INTERP_CUBICSPLINE: i32 = 2;

/// Material texture slots. gltf_material_tex packs one slot entry into
/// an i64: (slot << 32) | image index (-1 = the slot has no image).
const TEX_BASE_COLOR: i32 = 0;
const TEX_METALLIC_ROUGH: i32 = 1;
const TEX_NORMAL: i32 = 2;
const TEX_OCCLUSION: i32 = 3;
const TEX_EMISSIVE: i32 = 4;

/// A loaded glTF document (handle 0 = load failed; last_error() has
/// the reason). Destroy with gltf_destroy — double-destroy is a no-op.
struct GltfDoc {
    handle: u64,
}

fn gltf_load(path: const u8[:]) -> GltfDoc {
    return GltfDoc { eng_gltf_load(path) };
}

/// Self-contained files only (.glb, or .gltf whose buffers are data:
/// URIs) — a .gltf referencing sibling files has no directory to
/// resolve against, so it fails cleanly here (use gltf_load).
fn gltf_load_mem(data: const u8[:]) -> GltfDoc {
    return GltfDoc { eng_gltf_load_mem(data) };
}

fn gltf_destroy(doc: GltfDoc) {
    if doc.handle != 0 { eng_gltf_destroy(doc.handle); }
}

fn gltf_mesh_count(doc: GltfDoc) -> i32 { return eng_gltf_mesh_count(doc.handle); }
fn gltf_prim_count(doc: GltfDoc, mesh: i32) -> i32 { return eng_gltf_prim_count(doc.handle, mesh); }
fn gltf_material_count(doc: GltfDoc) -> i32 { return eng_gltf_material_count(doc.handle); }
fn gltf_node_count(doc: GltfDoc) -> i32 { return eng_gltf_node_count(doc.handle); }
fn gltf_scene_count(doc: GltfDoc) -> i32 { return eng_gltf_scene_count(doc.handle); }
fn gltf_skin_count(doc: GltfDoc) -> i32 { return eng_gltf_skin_count(doc.handle); }
fn gltf_anim_count(doc: GltfDoc) -> i32 { return eng_gltf_anim_count(doc.handle); }
fn gltf_image_count(doc: GltfDoc) -> i32 { return eng_gltf_image_count(doc.handle); }

// Names/URIs: up to 255 bytes (longer names truncate); empty when the
// element is unnamed or the image is embedded (bufferView, no URI).
fn gltf_mesh_name(doc: GltfDoc, mesh: i32) -> u8[>..] {
    var out: u8[>..] = [];
    if doc.handle == 0 { return out; }
    out.resize(256, 0);
    let n = eng_gltf_mesh_name(doc.handle, mesh, out);
    if n < 0 { out.resize(0, 0); return out; }
    out.resize(n, 0);
    return out;
}

fn gltf_material_name(doc: GltfDoc, mat: i32) -> u8[>..] {
    var out: u8[>..] = [];
    if doc.handle == 0 { return out; }
    out.resize(256, 0);
    let n = eng_gltf_material_name(doc.handle, mat, out);
    if n < 0 { out.resize(0, 0); return out; }
    out.resize(n, 0);
    return out;
}

fn gltf_node_name(doc: GltfDoc, node: i32) -> u8[>..] {
    var out: u8[>..] = [];
    if doc.handle == 0 { return out; }
    out.resize(256, 0);
    let n = eng_gltf_node_name(doc.handle, node, out);
    if n < 0 { out.resize(0, 0); return out; }
    out.resize(n, 0);
    return out;
}

fn gltf_skin_name(doc: GltfDoc, skin: i32) -> u8[>..] {
    var out: u8[>..] = [];
    if doc.handle == 0 { return out; }
    out.resize(256, 0);
    let n = eng_gltf_skin_name(doc.handle, skin, out);
    if n < 0 { out.resize(0, 0); return out; }
    out.resize(n, 0);
    return out;
}

fn gltf_anim_name(doc: GltfDoc, anim: i32) -> u8[>..] {
    var out: u8[>..] = [];
    if doc.handle == 0 { return out; }
    out.resize(256, 0);
    let n = eng_gltf_anim_name(doc.handle, anim, out);
    if n < 0 { out.resize(0, 0); return out; }
    out.resize(n, 0);
    return out;
}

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
fn gltf_prim_vert_count(doc: GltfDoc, mesh: i32, prim: i32) -> i64 {
    return eng_gltf_prim_vert_count(doc.handle, mesh, prim);
}
fn gltf_prim_index_count(doc: GltfDoc, mesh: i32, prim: i32) -> i64 {
    return eng_gltf_prim_index_count(doc.handle, mesh, prim);
}
/// Material index of a primitive (-1 = none).
fn gltf_prim_material(doc: GltfDoc, mesh: i32, prim: i32) -> i32 {
    return eng_gltf_prim_material(doc.handle, mesh, prim);
}

/// The primitive's indices as u32 (empty on a non-indexed primitive or
/// a failed copy).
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

fn gltf_prim_attr_count(doc: GltfDoc, mesh: i32, prim: i32) -> i32 {
    return eng_gltf_prim_attr_count(doc.handle, mesh, prim);
}
fn gltf_prim_attr_semantic(doc: GltfDoc, mesh: i32, prim: i32, attr: i32) -> i32 {
    return eng_gltf_prim_attr_semantic(doc.handle, mesh, prim, attr);
}
fn gltf_prim_attr_components(doc: GltfDoc, mesh: i32, prim: i32, attr: i32) -> i32 {
    return eng_gltf_prim_attr_components(doc.handle, mesh, prim, attr);
}

/// One attribute's dense float data (components * count floats; empty
/// on a failed copy).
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

/// PBR metallic-roughness factors: 9 floats — baseColor[0..3],
/// metallic[4], roughness[5], emissive[6..8] (glTF defaults when the
/// file omits them). Empty on a failed copy.
fn gltf_material_pbr(doc: GltfDoc, mat: i32) -> f32[>..] {
    var out: f32[>..] = [];
    if doc.handle == 0 { return out; }
    out.resize(9, 0.0);
    let got = eng_gltf_material_pbr(doc.handle, mat, out);
    if got != 9 { out.resize(0, 0.0); }
    return out;
}

fn gltf_material_tex_count(doc: GltfDoc, mat: i32) -> i32 {
    return eng_gltf_material_tex_count(doc.handle, mat);
}
/// One packed texture slot: (slot << 32) | image index (-1 = no image).
fn gltf_material_tex(doc: GltfDoc, mat: i32, i: i32) -> i64 {
    return eng_gltf_material_tex(doc.handle, mat, i);
}

// Node tree: parent/child indices, mesh/skin refs, local TRS transform.
fn gltf_node_parent(doc: GltfDoc, node: i32) -> i32 {
    return eng_gltf_node_parent(doc.handle, node);
}
fn gltf_node_child_count(doc: GltfDoc, node: i32) -> i32 {
    return eng_gltf_node_child_count(doc.handle, node);
}
fn gltf_node_child(doc: GltfDoc, node: i32, i: i32) -> i32 {
    return eng_gltf_node_child(doc.handle, node, i);
}
fn gltf_node_mesh(doc: GltfDoc, node: i32) -> i32 {
    return eng_gltf_node_mesh(doc.handle, node);
}
fn gltf_node_skin(doc: GltfDoc, node: i32) -> i32 {
    return eng_gltf_node_skin(doc.handle, node);
}
/// Local transform: 16 floats, column-major (stdlib mat layout).
fn gltf_node_transform(doc: GltfDoc, node: i32) -> f32[>..] {
    var out: f32[>..] = [];
    if doc.handle == 0 { return out; }
    out.resize(16, 0.0);
    let got = eng_gltf_node_transform(doc.handle, node, out);
    if got != 16 { out.resize(0, 0.0); }
    return out;
}

fn gltf_scene_root_count(doc: GltfDoc, scene: i32) -> i32 {
    return eng_gltf_scene_root_count(doc.handle, scene);
}
fn gltf_scene_root(doc: GltfDoc, scene: i32, i: i32) -> i32 {
    return eng_gltf_scene_root(doc.handle, scene, i);
}

// Skins: joint node indices + inverse bind matrices (16 floats,
// column-major; identities when the file omits inverseBindMatrices).
fn gltf_skin_joint_count(doc: GltfDoc, skin: i32) -> i32 {
    return eng_gltf_skin_joint_count(doc.handle, skin);
}
fn gltf_skin_joint(doc: GltfDoc, skin: i32, i: i32) -> i32 {
    return eng_gltf_skin_joint(doc.handle, skin, i);
}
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
fn gltf_anim_chan_count(doc: GltfDoc, anim: i32) -> i32 {
    return eng_gltf_anim_chan_count(doc.handle, anim);
}
fn gltf_anim_chan_node(doc: GltfDoc, anim: i32, chan: i32) -> i32 {
    return eng_gltf_anim_chan_node(doc.handle, anim, chan);
}
fn gltf_anim_chan_path(doc: GltfDoc, anim: i32, chan: i32) -> i32 {
    return eng_gltf_anim_chan_path(doc.handle, anim, chan);
}
fn gltf_anim_chan_interp(doc: GltfDoc, anim: i32, chan: i32) -> i32 {
    return eng_gltf_anim_chan_interp(doc.handle, anim, chan);
}
fn gltf_anim_keys(doc: GltfDoc, anim: i32, chan: i32) -> i64 {
    return eng_gltf_anim_keys(doc.handle, anim, chan);
}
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
