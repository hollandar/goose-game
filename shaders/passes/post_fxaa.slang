// post_fxaa.slang — the HDR post chain's FXAA pass (M2-T5, R-REN-7,
// DESIGN §8.1: "post: tonemap (ACES) -> FXAA -> present").
//
// Full-screen pass over the tonemap pass's LDR target (RGBA8, linear,
// finalLayout SHADER_READ_ONLY), written to the swapchain (the present
// pass — its format decides the sRGB encode on store). Rides the sky
// pipeline path (eng_render_pipeline_sky / eng_render_draw_sky) like
// post_tonemap: SV_VulkanVertexID screen-covering triangle, one
// uniform block + texture/sampler pair, depth off.
//
// The algorithm is the classic FXAA console preset (the FXAA 2.x
// whitepaper's compact variant, as ported across engines): an 8-neighbor
// luma range test gates the edge work, the gradient picks the edge
// direction, and the color comes from subsampled taps along it — the
// final luma-outside-range test rejects blends that overshoot the
// local neighborhood (the classic "no halo" guard). v1 ships this
// minimum (R-REN-7: "FXAA or TAA — v1: FXAA minimum"); the search-based
// FXAA 3.x quality presets and TAA are v1.1+ candidates.
//
// post.enabled = 0 is the exact passthrough (the center sample, unblended
// — the 144 test diffs an enabled/disabled pair and pins that flat
// regions stay byte-identical).
//
// std140 layout (reflected, not assumed): enabled @0, threshold @4,
// span_max @8, _pad @12..15, inv_res @16 (float2, 8-aligned), _pad
// @24..31 — 32-byte block.

struct PostFxaaUniforms {
    float enabled;    // 0 = exact passthrough (the center sample)
    float threshold;  // luma-contrast edge threshold (absolute, linear)
    float span_max;   // max tap reach along the edge direction, texels
    float _pad0;
    float2 inv_res;   // 1/viewport extent (texel-sized taps)
    float2 _pad1;
};

[[vk::binding(0, 0)]] ConstantBuffer<PostFxaaUniforms> post;
[[vk::binding(1, 0)]] Texture2D src_tex;     // the tonemap pass's LDR target
[[vk::binding(2, 0)]] SamplerState src_samp; // linear + clamp (post pass)

struct V2F {
    float4 pos : SV_Position;
    float2 uv  : TEXCOORD;
};

V2F vertMain(uint vid : SV_VulkanVertexID) {
    // Screen-covering triangle (the post_tonemap pass's expansion).
    float2 p;
    if (vid == 0u)      p = float2(-1.0, -1.0);
    else if (vid == 1u) p = float2( 3.0, -1.0);
    else                p = float2(-1.0,  3.0);
    V2F o;
    o.pos = float4(p, 0.0, 1.0);
    o.uv  = p * 0.5 + 0.5; // NDC top -> v 0 (top-down both spaces)
    return o;
}

// Rec. 601 luma (the FXAA presets' weights — perceptual-ish on the
// linear LDR the tonemap pass wrote; v1's luma-space choice, TAA would
// move it).
float luma(float3 c) {
    return dot(c, float3(0.299, 0.587, 0.114));
}

float4 fragMain(V2F i) : SV_Target {
    float4 rgbM = src_tex.Sample(src_samp, i.uv);
    if (post.enabled < 0.5) {
        return rgbM; // exact passthrough — flat regions stay byte-exact
    }

    // The 4 diagonal + center lumas (the console preset's neighborhood).
    float2 px = post.inv_res;
    float lumaNW = luma(src_tex.Sample(src_samp, i.uv + px * float2(-1.0, -1.0)).rgb);
    float lumaNE = luma(src_tex.Sample(src_samp, i.uv + px * float2( 1.0, -1.0)).rgb);
    float lumaSW = luma(src_tex.Sample(src_samp, i.uv + px * float2(-1.0,  1.0)).rgb);
    float lumaSE = luma(src_tex.Sample(src_samp, i.uv + px * float2( 1.0,  1.0)).rgb);
    float lumaM  = luma(rgbM.rgb);

    float lumaMin = min(lumaM, min(min(lumaNW, lumaNE), min(lumaSW, lumaSE)));
    float lumaMax = max(lumaM, max(max(lumaNW, lumaNE), max(lumaSW, lumaSE)));
    float rangeMax = lumaMax - lumaMin;

    // Flat (or below threshold): the exact center sample — the vast
    // majority of pixels, and the 144 test's byte-identity pin. The
    // threshold is the caller's (no hidden floor — a 0 value AA's
    // everything; M2-T6's cvar default picks a sane one).
    if (rangeMax < post.threshold) {
        return rgbM;
    }

    // Edge direction from the diagonal gradient (perpendicular to the
    // edge — taps run ALONG it).
    float2 dir;
    dir.x = -((lumaNW + lumaNE) - (lumaSW + lumaSE));
    dir.y =  ((lumaNW + lumaSW) - (lumaNE + lumaSE));

    // Reduce: keep the dominant axis, cap the tap reach at span_max
    // (the console preset's REDUCE_MUL = 1/8, REDUCE_MIN = 1/128).
    float dirReduce = max((lumaNW + lumaNE + lumaSW + lumaSE)
                          * 0.25 * 0.125, 0.0078125);
    float rcpDirMin = 1.0 / (min(abs(dir.x), abs(dir.y)) + dirReduce);
    dir = clamp(dir * rcpDirMin, -post.span_max, post.span_max) * px;

    // Subsample along the edge: the classic A/B blend (A = the two
    // taps flanking the center, B = A plus the ends).
    float3 rgbA = 0.5 * (src_tex.Sample(src_samp, i.uv + dir * (1.0 / 3.0 - 0.5)).rgb
                       + src_tex.Sample(src_samp, i.uv + dir * (2.0 / 3.0 - 0.5)).rgb);
    float3 rgbB = rgbA * 0.5 + 0.25
                * (src_tex.Sample(src_samp, i.uv + dir * -0.5).rgb
                 + src_tex.Sample(src_samp, i.uv + dir *  0.5).rgb);

    // The no-halo guard: a blend whose luma escapes the local
    // neighborhood overshoots the edge — keep the center instead.
    float lumaB = luma(rgbB);
    if (lumaB < lumaMin || lumaB > lumaMax) {
        return rgbM;
    }
    return float4(rgbB, rgbM.a);
}
