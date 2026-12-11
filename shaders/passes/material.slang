// M1-T6: the material parameter block (R-ASSET-7, DESIGN §6.3/§8.2).
//
// Declaration-only, reflection-only pass: no entry point, no SPIR-V.
// tools/build_shaders.py reflects it with slangc -no-codegen so the
// uniform layout (std140 offsets/sizes) and the .mat schema keys come
// from Slang reflection — never hand-computed (DESIGN §6.3 rule 1:
// hand-written uniform structs are forbidden). M1-T7's mesh_pbr pass
// declares the same block against a real entry point; this file is
// the single source of truth for the block layout that assets.goose's
// flat f32[16] mirror and the .mat sidecar I/O consume via the
// generated render_bindings tables.
//
// Fields: the glTF metallic-roughness parameters (baseColorFactor,
// metallicFactor, roughnessFactor, emissiveFactor) plus the texture
// transform (tiling/offset) R-ASSET-7 requires. Texture bindings are
// engine-side slots, not declared here — the reflected sampler set
// arrives with M1-T7's PBR pass.
//
// std140 layout (reflected, not assumed): base_color @0 (16 B),
// metal_rough @16 (8 B), emissive @32 (12 B data, 16 B slot), tiling
// @48 (8 B), offset @56 (8 B) — 64-byte block, no waste.

struct PbrUniforms {
    float4 base_color;   // albedo tint / baseColorFactor
    float2 metal_rough;  // metallicFactor, roughnessFactor
    float3 emissive;     // emissiveFactor
    float2 tiling;       // UV scale
    float2 offset;       // UV shift
};

[[vk::binding(0, 0)]]
ConstantBuffer<PbrUniforms> material;
