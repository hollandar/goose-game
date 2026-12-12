// skybox.slang — the skybox background pass (M1-T9, R-SKY-1/2).
//
// Drawn FIRST, full-screen, with depth test + write OFF (the C pipeline
// path eng_render_pipeline_sky pins both off — the sky is the background;
// geometry drawn after it covers whatever it painted). No vertex buffer:
// vertMain expands SV_VulkanVertexID into a screen-covering triangle
// (the same SV_VulkanVertexID spelling triangle.slang documents — SV_VertexID
// lowers to gl_VertexIndex - gl_BaseVertex on the SPIR-V target and
// lavapipe segfaults compiling it).
//
// Clip z = 0.0 on purpose: with depth off the value is irrelevant to
// rendering, and the near-plane value keeps an accidental depth write
// observable (a z = w sky would write the clear value 1.0 and silently
// pass the depth-write regression the 99_skybox golden pins).
//
// Ray reconstruction: the fragment gets the pixel's NDC xy (the varying
// interpolates exactly at pixel centers — w = 1 everywhere on this
// triangle), and the view direction unprojects the FAR plane through the
// inverse view-projection and subtracts the camera position — the same
// ray convention 97_pbr_sphere's reference verifies against the GPU:
//     fw  = mul(inv_view_proj, float4(ndc, 1.0, 1.0))   (z = 1 = far)
//     dir = normalize(fw.xyz / fw.w - cam_pos)
// (A w = 0 input would NOT work here: the inverse projection maps every
// w = 0 vector to a view-space vector with zero z — no forward component,
// NaN at the pixel the ray hits dead-on. The far point minus the eye is
// exact for any projection, and translation-invariant like a sky at
// infinity must be: moving the camera moves the far point and the eye
// together, leaving dir unchanged.)
//
// Equirectangular sampling (the engine's pinned convention, mirrored by
// sky.goose and the 99_skybox reference):
//     u = atan2(dir.z, dir.x) / (2*pi) + 0.5   (dir +x -> u 0.5, +z -> 0.75)
//     v = acos(clamp(dir.y, -1, 1)) / pi       (0 = zenith = texture row 0)
// The sampler wraps u (REPEAT) and clamps v (CLAMP_TO_EDGE); the fixture
// is row 0 = zenith.
//
// The cubemap path (params.y > 0.5) samples the direction directly —
// declared + reflected now so the binding layout is stable, but the
// engine has no cubemap texture import yet; it arrives with M1-T10's
// prefiltered environment (R-REN-4). v1 ships the equirect path only.
//
// std140 layout (reflected, not assumed): inv_view_proj @0 (64 B),
// rotation @64 (64 B), cam_pos @128 (12 B, 16 B slot), params @144
// (16 B) — 160-byte block.

struct SkyUniforms {
    float4x4 inv_view_proj; // inverse(proj * view): NDC -> world ray
    float4x4 rotation;      // sky rotation (R-SKY-2); columns, mat.goose order
    float3   cam_pos;       // world space (ray unproject; mesh_pbr's field)
    float4   params;        // x = intensity/exposure, y = cubemap flag (0/1),
                            // z/w reserved (0)
};

[[vk::binding(0, 0)]] ConstantBuffer<SkyUniforms> sky;
[[vk::binding(1, 0)]] Texture2D env_tex;      // equirectangular environment
[[vk::binding(2, 0)]] SamplerState env_samp;  // REPEAT u / CLAMP v
[[vk::binding(3, 0)]] TextureCube env_cube;   // cubemap path (M1-T10)
[[vk::binding(4, 0)]] SamplerState env_cube_samp;

struct V2F {
    float4 pos : SV_Position;
    float2 ndc : TEXCOORD; // the pixel's NDC xy (ray reconstruction)
};

static const float INV_2PI = 0.15915494309189535; // 1 / (2*pi)
static const float INV_PI  = 0.3183098861837907;  // 1 / pi

V2F vertMain(uint vid : SV_VulkanVertexID) {
    // Screen-covering triangle: (-1,-1), (3,-1), (-1,3) contains the whole
    // [-1,1]^2 NDC square (x + y < 2 half-plane, clipped by x > -1, y > -1).
    // Vulkan NDC (y = -1 is the top row) does not matter for coverage — the
    // triangle is symmetric about both axes' extremes.
    float2 p;
    if (vid == 0u)      p = float2(-1.0, -1.0);
    else if (vid == 1u) p = float2( 3.0, -1.0);
    else                p = float2(-1.0,  3.0);
    V2F o;
    o.pos = float4(p, 0.0, 1.0);
    o.ndc = p;
    return o;
}

float4 fragMain(V2F i) : SV_Target {
    // View direction through the pixel: unproject the far plane (z = 1,
    // this engine's NDC depth convention — mat.goose's perspective maps
    // near -> 0, far -> 1) and subtract the camera position. Exact for
    // any projection; translation-invariant (the sky sits at infinity).
    float4 fw = mul(sky.inv_view_proj, float4(i.ndc, 1.0, 1.0));
    float3 dir = normalize(fw.xyz / fw.w - sky.cam_pos);
    // Sky rotation (R-SKY-2): w = 0 keeps it directional.
    dir = normalize(mul(sky.rotation, float4(dir, 0.0)).xyz);

    float3 col;
    if (sky.params.y > 0.5) {
        col = env_cube.Sample(env_cube_samp, dir).rgb;
    } else {
        float u = atan2(dir.z, dir.x) * INV_2PI + 0.5;
        float v = acos(clamp(dir.y, -1.0, 1.0)) * INV_PI;
        col = env_tex.Sample(env_samp, float2(u, v)).rgb;
    }
    // Intensity/exposure (R-SKY-2); linear radiance in, the swapchain
    // format decides the encode on store (mesh_pbr convention).
    return float4(col * sky.params.x, 1.0);
}
