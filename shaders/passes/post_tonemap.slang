// post_tonemap.slang — M2-T5 (R-REN-7): the HDR post chain's tonemap
// pass. Samples the scene's RGBA16F HDR target, applies fixed exposure
// and a selectable tonemap curve, writes the linear LDR target the FXAA
// pass reads. Full-screen pass: no vertex input, depth test + write off,
// rides the same sky pipeline shape (one UBO + one texture/sampler pair,
// eng_render_pipeline_sky / eng_render_draw_sky).
//
// Curves (post.curve — the "selectable curve" of R-REN-7):
//   0: ACES (Stephen Hill's fitted RRT+ODT — the filmic standard; the
//      same fit Filament and most engines ship)
//   1: Reinhard extended (x / (1 + x)) — the classic, gentler knee
//   2: Linear clamp (saturate) — the reference path the 144 test
//      contrasts against: without tonemapping, everything >= 1 blows
//      out to 255, which is exactly what the histogram probe detects.
//
// Exposure is FIXED in v1 (exposure uniform, the scene's default 1.0);
// adaptive exposure is the v1.1 follow-up the plan parks it under.
//
// Color space: the HDR target holds LINEAR radiance (RGBA16F — no sRGB
// encode), the LDR target is also linear (R8G8B8A8_UNORM — the swapchain
// format's sRGB decision happens on the FXAA pass's store to the
// swapchain, the mesh_pbr convention). So this pass does NOT sRGB-decode
// the source (it is linear) and does NOT sRGB-encode the output (the
// target is linear; the display encode is the present pass's format's
// job).
//
// SV_VulkanVertexID spelling (triangle.slang's note): SV_VertexID lowers
// to gl_VertexIndex - gl_BaseVertex on the SPIR-V target and lavapipe
// segfaults compiling that; SV_VulkanVertexID keeps it a plain vertex id.

struct PostUniforms {
    float exposure; // fixed exposure multiplier v1 (v1.1: adaptive)
    float curve;    // 0 = ACES, 1 = Reinhard extended, 2 = linear clamp
    float2 _pad;
};

[[vk::binding(0, 0)]] ConstantBuffer<PostUniforms> post;
[[vk::binding(1, 0)]] Texture2D hdr_tex;     // scene target (RGBA16F, linear)
[[vk::binding(2, 0)]] SamplerState hdr_samp; // linear, clamp

struct V2F {
    float4 pos : SV_Position;
    float2 uv  : TEXCOORD;
};

V2F vertMain(uint vid : SV_VulkanVertexID) {
    // Screen-covering triangle: (-1,-1), (3,-1), (-1,3) covers the whole
    // NDC square with one primitive (the skybox pass's trick).
    float2 p;
    if (vid == 0u)      p = float2(-1.0, -1.0);
    else if (vid == 1u) p = float2( 3.0, -1.0);
    else                p = float2(-1.0,  3.0);
    V2F o;
    o.pos = float4(p, 0.0, 1.0);
    // Vulkan's framebuffer y runs top-down like the texture's v (both
    // spaces agree), so the straightforward NDC -> uv mapping needs no
    // flip. Pixel centers land exactly on texel centers (uv =
    // (px + 0.5) / W), which is what makes the post chain's pixel-center
    // sampling exact — the 144 test's goldens rely on it.
    o.uv = p * 0.5 + 0.5;
    return o;
}

// --- tonemap curves ------------------------------------------------------------

// Stephen Hill's ACES fit (the RRT+ODT approximation): input/output
// matrices into ACEScg-ish space, a rational fit per channel, then the
// output matrix. Monotonic, rolls off toward ~1 without a hard clip up
// to the matrices' working range; saturate() at the end only touches
// the extreme tail.
//
// LAYOUT: the numbers are Hill's / Filament's (Filament's ACES.frag
// writes them as GLSL mat3(vec3, vec3, vec3) = COLUMNS). Slang's flat
// float3x3 constructor is ROW-major and mul(M, v) is M*v, so the rows
// here are the transpose of Filament's columns — the same effective
// linear map. The row sums are 1, which is the white-preserving
// property (mul(M, (g,g,g)) = (g,g,g)): grays stay grays through both
// matrices, which is what the 144 test's gray-strip goldens exploit.
static const float3x3 ACES_IN_MAT = float3x3(
    0.59719, 0.35458, 0.04823,
    0.07600, 0.90834, 0.01566,
    0.02840, 0.13383, 0.83777);
static const float3x3 ACES_OUT_MAT = float3x3(
     1.60475, -0.53108, -0.07367,
    -0.10208,  1.10813, -0.00605,
    -0.00327, -0.07276,  1.07602);

float3 rrt_odt_fit(float3 v) {
    float3 a = v * (v + 0.0245786) - 0.000090537;
    float3 b = v * (0.983729 * v + 0.432951) + 0.238081;
    return a / b;
}

float3 tonemap_aces(float3 c) {
    c = mul(ACES_IN_MAT, c);
    c = rrt_odt_fit(c);
    c = mul(ACES_OUT_MAT, c);
    return saturate(c);
}

// Reinhard extended: x / (1 + x). Same 1.0 asymptote as ACES, gentler
// knee — the "old faithful" comparison curve.
float3 tonemap_reinhard(float3 c) {
    return c / (1.0 + c);
}

// Linear clamp: the no-tonemapping reference. saturate() hard-clips at
// 1.0 — the blowout the 144 probe measures against the ACES path.
float3 tonemap_linear(float3 c) {
    return saturate(c);
}

float4 fragMain(V2F i) : SV_Target {
    float3 hdr = hdr_tex.Sample(hdr_samp, i.uv).rgb;
    float3 x = hdr * post.exposure;
    if (post.curve < 0.5) {
        x = tonemap_aces(x);
    } else if (post.curve < 1.5) {
        x = tonemap_reinhard(x);
    } else {
        x = tonemap_linear(x);
    }
    return float4(x, 1.0);
}
