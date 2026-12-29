// sky — the environment/skybox singleton (M1-T9, R-SKY-1/2) and the
// distance-fog parameters (R-SKY-4 v1).
//
// The Environment is what the skybox background pass draws: an
// equirectangular (or, from M1-T10 on, cubemap) environment texture, an
// Euler rotation (R-SKY-2 — the sky spins independently of the camera),
// and an intensity/exposure multiplier. The Fog is mesh_pbr's frame
// block tail: an exponential distance-fog color + density (R-SKY-4 v1 —
// height fog and sky-tied color are the stretch).
//
// Conventions (pinned by test/unit/99_skybox against a CPU reference):
// - Equirectangular UVs are three.js-style, the same spelling the
//   skybox.slang shader uses (equirect_uv() below is the canonical
//   mirror — keep all three in sync):
//       u = atan2(dir.z, dir.x) / (2*pi) + 0.5   (+x -> 0.5, +z -> 0.75)
//       v = acos(clamp(dir.y, -1, 1)) / pi       (0 = zenith = row 0)
//   The sampler wraps u (REPEAT) and clamps v (CLAMP_TO_EDGE).
// - Rotation is Ry(yaw) * Rx(pitch) * Rz(roll) (columns, stdlib mat),
//   applied to the view ray with w = 0 — directional, translation-free.
// - All uniform data is f32 (the blocks are f32 std140); angles are
//   radians.
// - The packers below are the single source of truth for the two block
//   layouts, read from render_bindings' reflected tables (never
//   hand-computed offsets): sky_block() for the sky pass, pack_fog() +
//   fog_frame_index() for mesh_pbr's frame tail.
namespace sky;

import std;              // clamp
import math;             // atan2, acos
import vec;              // vec3, vec2
import mat;              // rotate_x/y/z, mul
import render_bindings;  // reflected block layouts (generated)

/// Module name, for import verification and diagnostics.
/// Example:
///     let n = sky::name();
fn name() -> u8[:] { "sky" }

// === Environment / Sky singleton (R-SKY-1/2) =====================================

/// The scene's environment: what the skybox pass draws and what M1-T10's
/// IBL will sample from. tex/samp are GPU handles (0 = none — the
/// pipeline's white fallback stands in); intensity multiplies the sampled
/// radiance (an exposure control, R-SKY-2); blur is the environment-level
/// reflection-blur amount (R-SKY-2 — see the field note); cubemap selects
/// the shader's TextureCube path (the cubemap texture import arrives with
/// M1-T10 — until then keep it false).
struct Environment {
    tex:       u64,   // equirectangular environment texture handle
    samp:      u64,   // sampler handle (REPEAT u / CLAMP v recommended)
    yaw:       f32,   // Euler rotation, radians (R-SKY-2)
    pitch:     f32,
    roll:      f32,
    intensity: f32,   // radiance multiplier / exposure (R-SKY-2)
    // R-SKY-2's third parameter: the environment-level reflection-blur
    // amount. The per-surface blur mechanism is the material roughness
    // selecting a mip on the prefiltered environment cube (R-REN-5's IBL
    // chain — shipped); this field is the sky-side control point a global
    // IBL mip-bias would read. Consuming it as a uniform bias is a
    // render-side follow-up (recorded in REQUIREMENTS §18.13) — exposing
    // the parameter is what R-SKY-2 asks for.
    blur:      f32,   // reflection-blur amount (R-SKY-2); 0 = per-material
    cubemap:   bool,  // sample env_cube instead of the equirect path
}

/// No environment (tex 0 = the fallback white stands in; the sky draws
/// flat). intensity 1.0 = untouched radiance; blur 0 = per-material.
/// Example:
///     var e = sky::environment_new();
fn environment_new() -> Environment {
    return Environment {
        tex:       0, samp: 0, yaw: 0.0, pitch: 0.0, roll: 0.0,
        intensity: 1.0, blur: 0.0, cubemap: false,
    };
}

var g_env = environment_new();

/// The current environment (a copy — mutate via set_environment).
/// Example:
///     let e = sky::environment();
fn environment() -> Environment { return g_env; }

/// Replace the environment (the game sets this once at startup / when
/// the level changes; the skybox pass reads it every frame).
/// Example:
///     sky::set_environment(sky::environment_new());
fn set_environment(e: Environment) { g_env = e; }

/// The sky rotation matrix Ry(yaw) * Rx(pitch) * Rz(roll) (R-SKY-2):
/// stdlib mat columns, applied by the shader to the view ray with w = 0
/// (directional — no translation).
/// Example:
///     var e = sky::environment_new();
///     e.yaw = 1.5708;   // 90 degrees
///     let r = sky::sky_rotation(e);
fn sky_rotation(e: Environment) -> vec4<f32>[4] {
    return mul(rotate_y(e.yaw), mul(rotate_x(e.pitch), rotate_z(e.roll)));
}

/// float4x4 (columns) -> flat column-major 16 floats (std140 mat4).
/// Example:
///     let f = sky::flat16(sky::sky_rotation(sky::environment()));
fn flat16(m: vec4<f32>[4]) -> f32[16] {
    return [m[0].x, m[0].y, m[0].z, m[0].w,
            m[1].x, m[1].y, m[1].z, m[1].w,
            m[2].x, m[2].y, m[2].z, m[2].w,
            m[3].x, m[3].y, m[3].z, m[3].w];
}

/// The sky uniform block (render_bindings' reflected 160-byte std140
/// layout / 40 floats): inv_view_proj (inverse of proj*view — the
/// shader's far-plane unproject), rotation (sky_rotation), cam_pos (the
/// ray unproject subtracts it; mesh_pbr's field, same convention),
/// params (x = intensity, y = cubemap flag, z/w reserved 0). Exactly
/// what render::draw_sky's `frame` argument wants.
///
/// Example:
///     var e = sky::environment_new();
///     var iv: vec4<f32>[4] = [vec4<f32> { 1.0, 0.0, 0.0, 0.0 },
///                             vec4<f32> { 0.0, 1.0, 0.0, 0.0 },
///                             vec4<f32> { 0.0, 0.0, 1.0, 0.0 },
///                             vec4<f32> { 0.0, 0.0, 0.0, 1.0 }];
///     let blk = sky::sky_block(iv, vec3<f32> { 0.0, 0.0, 0.0 }, e);
fn sky_block(inv_view_proj: vec4<f32>[4], cam_pos: vec3<f32>,
             e: Environment) -> f32[40] {
    var out: f32[40] = [0.0; 40];
    let iv = flat16(inv_view_proj);
    let ro = flat16(sky_rotation(e));
    let iv0 = render_bindings::SKYBOX_DEFAULT_SKY_INV_VIEW_PROJ_OFFSET / 4;
    let ro0 = render_bindings::SKYBOX_DEFAULT_SKY_ROTATION_OFFSET / 4;
    let cp0 = render_bindings::SKYBOX_DEFAULT_SKY_CAM_POS_OFFSET / 4;
    let pa0 = render_bindings::SKYBOX_DEFAULT_SKY_PARAMS_OFFSET / 4;
    var k: i64 = 0;
    while k < 16 {
        out[iv0 + k] = iv[k];
        out[ro0 + k] = ro[k];
        k += 1;
    }
    out[cp0] = cam_pos.x;
    out[cp0 + 1] = cam_pos.y;
    out[cp0 + 2] = cam_pos.z;
    out[pa0] = e.intensity;
    out[pa0 + 1] = if e.cubemap { 1.0 } else { 0.0 };
    return out;
}

/// The equirectangular UV of a world/view direction (the pinned
/// convention — three.js-style, row 0 = zenith; skybox.slang and the
/// 99_skybox CPU reference mirror this exactly). u wraps, v is 0 at the
/// zenith and 1 at the nadir.
/// Example:
///     let uv = sky::equirect_uv(vec3<f32> { 0.0, 1.0, 0.0 });   // zenith -> { 0.5, 0.0 }
fn equirect_uv(dir: vec3<f32>) -> vec2<f32> {
    let inv_2pi = 0.15915494309189535; // 1 / (2*pi)
    let inv_pi = 0.3183098861837907;   // 1 / pi
    let u = atan2(dir.z, dir.x) * inv_2pi + 0.5;
    let v = acos(clamp(dir.y, -1.0, 1.0)) * inv_pi;
    return vec2<f32> { u, v };
}

// === Distance fog (R-SKY-4 v1) ====================================================

/// mesh_pbr's exponential distance fog: `transmittance =
/// exp(-density * distance)`, `color = lerp(color_fog, color,
/// transmittance)`. density 0 is the exact no-op (the pre-fog goldens);
/// density is in 1/meters. The fog applies to the full shaded radiance
/// (emissive included — it is part of the pixel).
struct Fog {
    color:   vec3<f32>, // linear fog color (the sky horizon color, typically)
    density: f32,       // 1/meters; 0 = fog off
}

/// Fog off (the identity).
/// Example:
///     var f = sky::fog_new();
fn fog_new() -> Fog { return Fog { color: vec3<f32> { 0.0, 0.0, 0.0 }, density: 0.0 }; }

var g_fog = fog_new();

/// The current fog (a copy — mutate via set_fog).
/// Example:
///     let f = sky::fog();
fn fog() -> Fog { return g_fog; }

/// Replace the fog parameters.
/// Example:
///     var f = sky::fog_new();
///     f.color = vec3<f32> { 0.4, 0.5, 0.6 };   // the horizon color
///     f.density = 0.02;                          // 1/meters
///     sky::set_fog(f);
fn set_fog(f: Fog) { g_fog = f; }

/// Fog as the 4 floats mesh_pbr's frame block wants: rgb = linear fog
/// color, a = density (the block's `float4 fog` field).
/// Example:
///     let fp = sky::pack_fog(sky::fog());
fn pack_fog(f: Fog) -> f32[4] {
    return [f.color.x, f.color.y, f.color.z, f.density];
}

/// The float index where pack_fog's 4 floats land in the mesh_pbr frame
/// block (render_bindings' reflected MESH_PBR_DEFAULT_FRAME_FOG_OFFSET).
/// Fogging an otherwise-zeroed 48-float frame:
/// Example:
///     var frame: f32[48] = [0.0; 48];
///     var fp = sky::pack_fog(sky::fog());
///     var i = sky::fog_frame_index();
///     frame[i] = fp[0]; frame[i + 1] = fp[1];
///     frame[i + 2] = fp[2]; frame[i + 3] = fp[3];
fn fog_frame_index() -> i64 {
    return render_bindings::MESH_PBR_DEFAULT_FRAME_FOG_OFFSET / 4;
}
