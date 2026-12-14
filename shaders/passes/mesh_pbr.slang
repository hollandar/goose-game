// mesh_pbr.slang — the mesh PBR pass (M1-T7, R-REN-3).
//
// First real draw path: indexed vertex input through the engine's mesh
// format (48-byte interleaved {pos3, nrm3, tan4, uv2}), the material
// block (PbrUniforms — the SAME reflected layout assets.goose mirrors
// and render_bindings reflects from material.slang), a frame block
// (view/proj + one directional light + camera position + distance-fog
// parameters, R-SKY-4), and a push-constant world matrix (per-node
// draws, ADR-04: transforms live CPU-side, so the world matrix is not a
// uniform-buffer field).
//
// Shading (R-REN-3): Cook-Torrance GGX specular (Smith height-
// correlated visibility, Schlick Fresnel) + energy-conserving diffuse
// (Lambert x (1 - metalness)), metallic-roughness workflow with glTF
// texture semantics — every texture multiplies its factors, so the
// engine's fallback bindings (white / flat-normal 1x1, ADR-06) make an
// empty slot an identity:
//   albedo    = base_color    x albedo_tex
//   metallic  = metallicFactor x metal_rough_tex.b
//   roughness = roughnessFactor x metal_rough_tex.g
//   normal    = tangent-space normal_tex (vertex TBN; meshes without
//               TANGENT keep the vertex normal — glTF requires
//               TANGENT for normal maps)
//   occlusion = occlusion_tex, applied to the lit color (the direct
//               term and — under PBR_IBL — the IBL term: ambient
//               occlusion proper, M1-T10; the fallback is 1.0 = no-op)
//   emissive  = emissive      x emissive_tex
// The default variants shade one directional light (the frame block's
// light_dir/light_color).
//
// M2-T1 (R-REN-5) adds the 'pbr_lights' variant: the per-view culled
// light list (scene.goose's light_list_build — frustum + range) rides a
// storage buffer at binding 14 and the fragment stage loops over it
// instead of the frame block's single directional light. The frame and
// material blocks are UNCHANGED, so the default variant (and every
// golden built on it) is untouched; the list path reproduces the
// single-light result when the list carries exactly that one light
// (test/unit/120_lights pins the equivalence).
//
// M2-T2 (R-REN-5) adds the combined 'pbr_lights_ibl' variant: both
// defines compose — the light list replaces the frame block's single
// directional light (PBR_LIGHTS) and the split-sum IBL terms add onto
// the direct-lighting result (PBR_IBL). M2-T1's attenuation curve
// (inverse-square x the smooth range window q^2, spot smoothstep cone)
// is the shipping curve; test/unit/130_light_types pins the per-light-
// type goldens and the energy law (2x distance ≈ 1/4 intensity).
//
// M2-T3a (R-REN-6) adds the 'pbr_lights_shadows' variant: SHADOWS
// composes with PBR_LIGHTS — the frame block grows shadow_vp +
// shadow_params and the sun's shadow map (a depth-only pass into a
// D32_SFLOAT texture, shaders/passes/shadow_depth.slang) rides
// bindings 15/16. Directional lights whose record carries the shadow
// flag (pos_dir.w, packed by scene.goose's light_pack_rec) multiply
// their contribution by a PCF'd visibility term. The frame block and
// binding set are UNCHANGED for every other variant, so all existing
// goldens are untouched (the default variant's 192-byte frame block
// is pinned by every golden test).
//
// Conventions:
//   * All shading math is LINEAR. The swapchain format decides whether
//     sRGB encoding happens on store (sRGB-correct output, R-REN-3);
//     the shader writes linear radiance either way. Sampled textures
//     decode through the sampler (albedo uploads as sRGB -> linear).
//   * Vertex inputs arrive at locations 0..3 in declaration order
//     (pos 0, nrm 1, tan 2, uv 3) — the C pipeline creation pins the
//     same locations (eng_render_pipeline_mesh's vertex input state).
//   * Descriptor set 0 bindings (render_bindings reflects them):
//       0 material CB (fragment)      1 frame CB (vertex + fragment)
//       2/3   albedo  tex/sampler     4/5  metal-rough tex/sampler
//       6/7   normal  tex/sampler     8/9  occlusion tex/sampler
//       10/11 emissive tex/sampler
//       12/13 env cube tex/sampler    (PBR_IBL variants — M1-T10)
//       14    light list SSBO         (PBR_LIGHTS variants — M2-T1)
//       15/16 shadow map tex/sampler  (SHADOWS variants — M2-T3a)
//     Push constant: world matrix (64 B, both stages).
//
// Variants (build_shaders.py):
//   default            normals on (full TBN path)
//   pbr_no_normal      normals off — flat +Z, no tangent frame
//                      (PLAN M1-T7's "specialization: normals on/off")
//   pbr_ibl            default + image-based lighting from a prefiltered
//                      cubemap (bindings 12/13; M1-T10, R-REN-4). The
//                      frame/material blocks are UNCHANGED, so an
//                      unbound cube slot (the pipeline's 1x1 black cube
//                      fallback = zero radiance) reproduces the default
//                      variant's output exactly — the 100_ibl test pins
//                      that identity.
//   pbr_lights         default + the per-view light-list loop over the
//                      binding-14 storage buffer (M2-T1, R-REN-5). The
//                      budget is the PBR_LIGHT_BUDGET constant below
//                      (per-permutation, overridable with -D); the
//                      builder orders directional lights first, so a
//                      budget overrun drops punctual lights before the
//                      sun.
//   pbr_lights_ibl     pbr_lights + PBR_IBL (M2-T2, R-REN-5): the light
//                      list drives the direct term and the prefiltered
//                      cube adds the ambient/split-sum terms on top
//                      (bindings 12/13 + 14, normals on).
//   pbr_lights_shadows pbr_lights + SHADOWS (M2-T3a, R-REN-6): the sun's
//                      shadow map (bindings 15/16) darkens the
//                      directional lights that carry the shadow flag;
//                      the frame block grows shadow_vp + shadow_params
//                      (272 bytes — the other variants keep 192).

struct PbrUniforms {
    float4 base_color;  // linear albedo tint (glTF baseColorFactor)
    float2 metal_rough; // metallicFactor, roughnessFactor
    float3 emissive;    // linear emissive (glTF emissiveFactor)
    float2 tiling;
    float2 offset;
};

struct FrameUniforms {
    float4x4 view;      // world -> view
    float4x4 proj;      // view -> clip
    float3   light_dir; // TOWARD the light, world space, normalized
    float3   light_color;
    float3   cam_pos;   // world space (specular view vector)
    float4   fog;       // rgb = fog color (linear), w = density (1/m);
                        // density 0 = fog off (R-SKY-4 distance fog, v1)
#ifdef SHADOWS
    // M2-T3a (R-REN-6): the sun's shadow projection + sampling params,
    // SHADOWS variants only — every other variant's frame block stays
    // 192 bytes (the goldens' pinned layout), this one is 272.
    float4x4 shadow_vp;     // world -> shadow-map clip space (the sun's
                            // fit-to-view ortho projection)
    float4   shadow_params; // x: texel size (1/map_size), y: slope scale,
                            // z: constant bias (world m), w: depth per
                            // world unit (1/(ortho_far - ortho_near))
#endif
};

// --- Per-view light list (M2-T1, R-REN-5) -------------------------------------
//
// scene.goose's light_list_build culls the scene's Light components
// (frustum + range) and packs them into this block; the budget is the
// permutation constant below. std430: count + pad fill the first 16
// bytes, the records follow at offset 16 with a 64-byte stride.
//
// count is a FLOAT, not a uint: the C side copies plain f32 slices into
// the storage buffer (eng_render_draw_mesh's `lights`), so every field
// is f32 — the Goose side packs integers as exactly-representable
// floats (kind 0/1/2, count). The shader reads it as the loop bound.

#ifndef PBR_LIGHT_BUDGET
#define PBR_LIGHT_BUDGET 8
#endif

struct LightData {
    float4 pos_dir; // xyz: world position (point/spot) OR the normalized
                    //      direction TOWARD the light (directional — the
                    //      light entity's world +Z axis; it shines along
                    //      its -Z, the camera's forward convention).
                    //      w: shadow flag (M2-T3a — 1 = this directional
                    //      light casts the sun shadow map; punctual
                    //      lights ignore it, v1 has one shadow-casting
                    //      sun). Packed by scene.goose's light_pack_rec.
    float4 color;   // rgb: linear light color, w: intensity (multiplier).
    float4 params;  // x: range (point/spot, m — the window radius),
                    // y: kind (0 directional, 1 point, 2 spot),
                    // z: cos(outer half-angle), w: cos(inner half-angle)
                    //    (spot only; inner <= outer, degrees -> cos in
                    //    the builder).
    float4 spot_dir; // xyz: the direction the spot POINTS (world, from
                     // the light position — the entity's -Z axis); w
                     // unused. Zero for directional/point.
};

struct LightBlock {
    float count;   // valid records (<= PBR_LIGHT_BUDGET)
    float3 pad;
    LightData lights[PBR_LIGHT_BUDGET];
};

[[vk::binding(0, 0)]] ConstantBuffer<PbrUniforms> material;
[[vk::binding(1, 0)]] ConstantBuffer<FrameUniforms> frame;
[[vk::binding(2, 0)]] Texture2D albedo_tex;
[[vk::binding(3, 0)]] SamplerState albedo_samp;
[[vk::binding(4, 0)]] Texture2D metal_rough_tex;
[[vk::binding(5, 0)]] SamplerState metal_rough_samp;
[[vk::binding(6, 0)]] Texture2D normal_tex;
[[vk::binding(7, 0)]] SamplerState normal_samp;
[[vk::binding(8, 0)]] Texture2D occlusion_tex;
[[vk::binding(9, 0)]] SamplerState occlusion_samp;
[[vk::binding(10, 0)]] Texture2D emissive_tex;
[[vk::binding(11, 0)]] SamplerState emissive_samp;
#ifdef PBR_IBL
// M1-T10 (R-REN-4): the prefiltered environment cubemap + its sampler.
// Declared only in the pbr_ibl variant — the default variant's binding
// set (and every existing golden) is untouched. The cube's contents are
// prefiltered radiance (linear; UNORM upload): mip level l holds the
// l-th roughness band, so roughness selects the mip via lod_max below.
[[vk::binding(12, 0)]] TextureCube env_cube;
[[vk::binding(13, 0)]] SamplerState env_cube_samp;
#endif
#ifdef PBR_LIGHTS
// M2-T1 (R-REN-5): the per-view culled light list. Declared only in the
// pbr_lights variant — binding 14, read-only storage. The frame block's
// light_dir/light_color go unused here (the list carries the sun too);
// they stay in the block so every variant shares one reflected layout.
[[vk::binding(14, 0)]] StructuredBuffer<LightBlock> light_list;
#endif
#ifdef SHADOWS
// M2-T3a (R-REN-6): the sun's shadow map + its sampler. Declared only in
// the SHADOWS variants — every other variant's binding set (and every
// golden) is untouched. The map is a D32_SFLOAT depth texture written by
// the depth-only pass (shadow_depth.slang); the sampler is NEAREST +
// CLAMP_TO_EDGE (PCF taps offset it manually — linear would smear the
// depth edges). An unbound slot samples the pipeline's 1x1 white-texture
// fallback (depth 1.0 = fully lit): the sane no-shadow identity.
[[vk::binding(15, 0)]] Texture2D shadow_tex;
[[vk::binding(16, 0)]] SamplerState shadow_samp;
#endif

struct WorldPush {
    float4x4 world; // node transform (ADR-04: per-draw, CPU-side)
};
[[vk::push_constant]] ConstantBuffer<WorldPush> world;

struct V2F {
    float4 pos  : SV_Position;
    float3 nrm  : NORMAL;   // world-space normal (raw tangent follows)
    float4 tan  : TANGENT;  // world-space tangent.xyz + handedness.w
    float2 uv   : TEXCOORD;
    float3 vdir : TEXCOORD1; // world-space view direction (frag-normalize)
};

// --- Cook-Torrance GGX (R-REN-3) ---------------------------------------------
static const float PI = 3.14159265358979323846;

// GGX / Trowbridge-Reitz normal distribution.
float D_GGX(float NoH, float a) {
    float a2 = a * a;
    float d  = NoH * NoH * (a2 - 1.0) + 1.0;
    return a2 / max(PI * d * d, 1e-7);
}

// Smith height-correlated visibility (height-correlated = the "height-
// correlated" variant; k = a/2 remapped per the UE4 PBR in notes).
float V_Smith(float NoV, float NoL, float a) {
    float a2   = a * a;
    float gv   = NoL * sqrt(NoV * NoV * (1.0 - a2) + a2);
    float gl   = NoV * sqrt(NoL * NoL * (1.0 - a2) + a2);
    return 0.5 / max(gv + gl, 1e-7);
}

// Schlick Fresnel with the workflow's F0 (dielectric 0.04 <-> metal albedo).
float3 F_Schlick(float VoH, float3 f0) {
    return f0 + (1.0 - f0) * pow(clamp(1.0 - VoH, 0.0, 1.0), 5.0);
}

// Normal transform: (W^-1)^T, up to positive scale (the result is
// normalized at the call site). slangc 2026.24 has transpose +
// determinant but no inverse() (issue #1 P2 asked for the
// inverse-transpose; this is the manual route). With W's columns
// c0, c1, c2 the cofactor identity gives
//     (W^-1)^T ∝ [ c1×c2 | c2×c0 | c0×c1 ]   (columns),
// i.e. (W^-1)^T·n ∝ n.x·(c1×c2) + n.y·(c2×c0) + n.z·(c0×c1) — written
// with mul/cross only, so no matrix-indexing convention is involved.
// The dropped 1/det scale is positive for proper transforms (glTF node
// transforms are); a mirrored node would need the sign, which
// normalize() cannot restore — same limitation the raw-world path had.
float3 normalToWorld(float3x3 w, float3 n) {
    float3 c0 = mul(w, float3(1.0, 0.0, 0.0));
    float3 c1 = mul(w, float3(0.0, 1.0, 0.0));
    float3 c2 = mul(w, float3(0.0, 0.0, 1.0));
    return n.x * cross(c1, c2) + n.y * cross(c2, c0) + n.z * cross(c0, c1);
}

#ifdef SHADOWS
// --- Directional shadow map (M2-T3a, R-REN-6) ----------------------------------
//
// The sun's fit-to-view ortho depth map (shadow_depth.slang). Visibility
// for one fragment: project to the map, compare depths with a slope-
// scaled bias, average a 3x3 PCF kernel.
//
// NDC conventions (pinned by triangle.slang's header): the ortho
// projection is ZO — ndc.z in [0, 1] straight from the clip w-divide —
// and Vulkan's framebuffer y points DOWN (ndc.y = -1 is row 0), so the
// shadow uv needs NO y flip: v = ndc.y*0.5 + 0.5 lands on the same texel
// row the depth pass rasterized into.
float shadow_visibility(float3 p_world, float NoL) {
    float4 sc = mul(frame.shadow_vp, float4(p_world, 1.0));
    float3 ndc = sc.xyz / sc.w;
    float2 uv = float2(ndc.x * 0.5 + 0.5, ndc.y * 0.5 + 0.5);
    float d = ndc.z;
    // Outside the sun's ortho box (or behind the far plane): nothing was
    // rendered there that could occlude — lit.
    if (d > 1.0 || d < 0.0 || uv.x < 0.0 || uv.x > 1.0
        || uv.y < 0.0 || uv.y > 1.0) {
        return 1.0;
    }
    // Slope-scaled bias, world units -> map depth units: the constant
    // term keeps contact shadows attached to their caster, the
    // tan(slope) term grows the bias on grazing surfaces (the acne
    // direction — depth precision is worst there). NoL is clamped
    // [0, 1] at the call site; the 0.04 floor caps the grazing blow-up.
    float tan_slope = sqrt(max(1.0 - NoL * NoL, 0.0)) / max(NoL, 0.04);
    float bias = (frame.shadow_params.z + frame.shadow_params.y * tan_slope)
                 * frame.shadow_params.w;
    // 3x3 PCF: average of nine point compares one texel apart. A tap is
    // occluded when the stored depth is strictly nearer the sun than the
    // fragment's biased depth (step's edges: equal = lit). The texel
    // size is params.x on BOTH axes (params.y is the slope scale, not a
    // texel size).
    float texel = frame.shadow_params.x;
    float vis = 0.0;
    for (int dy = -1; dy <= 1; dy++) {
        for (int dx = -1; dx <= 1; dx++) {
            float dmap = shadow_tex.Sample(shadow_samp,
                                uv + float2(dx, dy) * texel).r;
            vis += step(d - bias, dmap);
        }
    }
    return vis / 9.0;
}
#endif

V2F vertMain(
    float3 position, // vertex-buffer location 0 (SV_Position output below)
    float3 nrm,      // 1
    float4 tan,      // 2
    float2 uv) {     // 3
    V2F o;
    float4 wp = mul(world.world, float4(position, 1.0));
    o.pos = mul(frame.proj, mul(frame.view, wp));
    // The glTF import stores object-space attributes (M1-T5). Normals
    // transform by the INVERSE-TRANSPOSE of the world 3x3 (issue #1 P2:
    // imported node transforms can be nonuniformly scaled, where the raw
    // world matrix skews normals off the surface). Tangents stay RAW
    // (no normalize): a mesh without TANGENT carries zeros, and
    // normalizing there would bake NaN into the interpolator — the
    // fragment stage checks degeneracy instead — and Gram-Schmidt
    // re-orthonormalizes T against the corrected N anyway.
    float3x3 w3 = (float3x3)world.world;
    o.nrm = normalize(normalToWorld(w3, nrm));
    o.tan = float4(mul(w3, tan.xyz), tan.w);
    o.uv  = uv;
    o.vdir = frame.cam_pos - wp.xyz;
    return o;
}

float4 fragMain(V2F i) : SV_Target {
    // --- material + geometry ------------------------------------------------
    float2 uv = i.uv * material.tiling + material.offset;
    float3 albedo = material.base_color.rgb
                   * albedo_tex.Sample(albedo_samp, uv).rgb;
    // glTF semantics: the metal-rough texture carries roughness in G,
    // metallic in B, both multiplied by the factors.
    float4 mr = metal_rough_tex.Sample(metal_rough_samp, uv);
    float metallic  = material.metal_rough.x * mr.b;
    float roughness = clamp(material.metal_rough.y * mr.g, 0.045, 1.0);
    float3 emissive = material.emissive
                    * emissive_tex.Sample(emissive_samp, uv).rgb;
    float occlusion = occlusion_tex.Sample(occlusion_samp, uv).r;

    // Normal: vertex normal (world) or flat +Z under the no-normal
    // specialization; tangent-space normal map through the vertex TBN
    // when the mesh carries a usable tangent.
    float3 N;
#ifdef PBR_NO_NORMAL
    N = float3(0.0, 0.0, 1.0);
#else
    N = normalize(i.nrm);
    float4 nt = normal_tex.Sample(normal_samp, uv) * 2.0 - 1.0;
    float tt = dot(i.tan.xyz, i.tan.xyz);
    if (tt > 1e-6) {
        // Gram-Schmidt re-orthonormalization; w carries glTF's
        // handedness sign (mirrored UVs flip the bitangent).
        float3 T = normalize(i.tan.xyz - N * dot(N, i.tan.xyz));
        float3 B = cross(N, T) * i.tan.w;
        N = normalize(T * nt.x + B * nt.y + N * nt.z);
    }
    // Degenerate tangent (mesh without TANGENT): keep the vertex normal
    // — the flat-normal fallback maps to it anyway, and glTF requires
    // TANGENT whenever a normal map is used.
#endif

    float3 V = normalize(i.vdir);
    // NoV is light-independent (the view vector); the IBL terms below
    // need it under every variant.
    float NoV = clamp(abs(dot(N, V)), 1e-4, 1.0);

    // --- direct lighting ------------------------------------------------------
    float  a  = roughness * roughness;
    float3 f0 = lerp(float3(0.04, 0.04, 0.04), albedo, metallic);
    // Energy conservation: diffuse keeps what Fresnel does not reflect.
    // The specular lobe carries the SAME Fresnel factor (issue #1 P2:
    // ks = F·D·V — a constant f0 underestimates grazing specular).
    float3 color;
#ifdef PBR_LIGHTS
    // Per-view light list (M2-T1, R-REN-5): the builder (scene.goose's
    // light_list_build) culls frustum + range and orders DIRECTIONAL
    // lights first, so a budget overrun drops punctual lights before the
    // sun. The loop bound is the block's count clamped to the budget —
    // both sides of the min are compile-time-ish integers the driver
    // can unroll.
    float3 P = frame.cam_pos - i.vdir; // the fragment's world position
    color = float3(0.0, 0.0, 0.0);
    uint nlights = min(uint(light_list[0].count), uint(PBR_LIGHT_BUDGET));
    for (uint li = 0; li < nlights; li++) {
        LightData ld = light_list[0].lights[li];
        float3 lcol = ld.color.rgb * ld.color.w;
        float3 L;
        float atten = 1.0;
        if (ld.params.y < 0.5) {
            // Directional: pos_dir is the (normalized) direction toward
            // the light; no attenuation.
            L = normalize(ld.pos_dir.xyz);
#ifdef SHADOWS
            // M2-T3a (R-REN-6): the shadow flag rides pos_dir.w (packed
            // by scene.goose's light_pack_rec). Only directional lights
            // cast — v1 is one sun, one fit-to-view map; punctual lights
            // ignore the flag (no per-light shadow slots yet).
            if (ld.pos_dir.w > 0.5) {
                atten *= shadow_visibility(P, clamp(dot(N, L), 0.0, 1.0));
            }
#endif
        } else {
            // Point/spot: inverse-square falloff with a smooth range
            // window (q^2 -> 0 at the range edge). M2-T2 refines the
            // exact curve + pins the 2x-distance energy sanity.
            float3 dv = ld.pos_dir.xyz - P;
            float dist = length(dv);
            L = dv / max(dist, 1e-6);
            atten = 1.0 / max(dist * dist, 1e-4);
            float q = clamp(1.0 - pow(dist / max(ld.params.x, 1e-4), 4.0),
                            0.0, 1.0);
            atten *= q * q;
            if (ld.params.y > 1.5) {
                // Spot cone: 1 inside the inner half-angle, 0 outside
                // the outer one, smoothstep between (spot_dir points
                // FROM the light; -L points from the light to the
                // fragment).
                float cd = dot(-L, normalize(ld.spot_dir.xyz));
                float co = ld.params.z;
                float ci = ld.params.w;
                float spot = (ci > co) ? smoothstep(co, ci, cd)
                                       : (cd >= co ? 1.0 : 0.0);
                atten *= spot;
            }
        }
        float3 H = normalize(V + L);
        float NoL = clamp(dot(N, L), 0.0, 1.0);
        float NoH = clamp(dot(N, H), 0.0, 1.0);
        float VoH = clamp(dot(V, H), 0.0, 1.0);
        float3 F = F_Schlick(VoH, f0);
        float3 kd = (float3(1.0) - F) * (1.0 - metallic);
        float3 ks = F * D_GGX(NoH, a) * V_Smith(NoV, NoL, a);
        color += (kd * (albedo / PI) + ks) * lcol * atten * NoL;
    }
#else
    float3 L = normalize(frame.light_dir);
    float3 H = normalize(V + L);
    float NoL = clamp(dot(N, L), 0.0, 1.0);
    float NoH = clamp(dot(N, H), 0.0, 1.0);
    float VoH = clamp(dot(V, H), 0.0, 1.0);
    float3 F = F_Schlick(VoH, f0);
    float3 kd = (float3(1.0) - F) * (1.0 - metallic);
    float3 ks = F * D_GGX(NoH, a) * V_Smith(NoV, NoL, a);
    color = (kd * (albedo / PI) + ks) * frame.light_color * NoL;
#endif

#ifdef PBR_IBL
    // --- image-based lighting (M1-T10, R-REN-4) -----------------------------
    // Split-sum approximation of the reflected-radiance integral over the
    // environment: prefiltered specular x analytic environment BRDF, plus
    // a diffuse irradiance term.
    //
    // Specular: the prefiltered cube's mip for this roughness, sampled
    // along the reflection direction. lod_max = log2(face width) — the
    // full-chain mapping (level l ~ roughness l/lod_max band); roughness
    // is already clamped to [0.045, 1] above, and the explicit LOD
    // clamps to the cube's top level for partial chains. The analytic
    // env BRDF is the Lagarde/Filament fit (split-sum's second factor:
    // f0 * A + B approximating the Fresnel-weighted lobe integral).
    //
    // Diffuse: the coarsest mip (all directions averaged — an irradiance
    // proxy) x albedo x (1 - metallic). For a uniform environment this
    // is exact (outgoing radiance = albedo * incident radiance).
    //
    // An unbound slot samples the pipeline's 1x1 BLACK cube fallback:
    // both terms are zero radiance, so the pbr_ibl variant with no cube
    // bound reproduces the default variant bit-for-bit (100_ibl pins it).
    float3 R = reflect(-V, N);
    uint env_w, env_h;
    env_cube.GetDimensions(env_w, env_h); // cube: width == height
    float lod_max = log2(float(env_w));
    float3 pre = env_cube.SampleLevel(env_cube_samp, R,
                                      roughness * lod_max).rgb;
    float3 irr = env_cube.SampleLevel(env_cube_samp, N, lod_max).rgb;
    float4 c0 = float4(-1.0, -0.0275, -0.572, 0.022);
    float4 c1 = float4(1.0, 0.0425, 1.0, -0.04);
    float4 rc = roughness * c0 + c1;
    float a004 = min(rc.x * rc.x, exp2(-9.28 * NoV)) * rc.x + rc.y;
    float2 ab = float2(-1.04, 1.04) * a004 + rc.zw;
    color += pre * (f0 * ab.x + ab.y) + irr * albedo * (1.0 - metallic);
#endif

    // Occlusion scales the lit color — direct AND (pbr_ibl) ambient:
    // this is the ambient-occlusion application M1-T7's comment deferred
    // to M1-T10.
    color = color * occlusion + emissive;

    // Distance fog (R-SKY-4 v1): exponential, exp(-density * dist); the
    // fragment's distance from the camera is |vdir| (cam_pos - world pos).
    // density 0 -> transmittance 1 -> exact no-op (the pre-fog goldens).
    // Emissive fogs with the rest (it is part of the pixel's radiance);
    // height fog / sky-tied color are the R-SKY-4 stretch.
    float fog_t = exp(-frame.fog.w * length(i.vdir));
    color = lerp(frame.fog.rgb, color, fog_t);

    return float4(color, material.base_color.a);
}
