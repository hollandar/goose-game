// M0-T9: the first engine pass (R-REN-10, DESIGN §8.1). HLSL 2020
// dialect; compiled by tools/build_shaders.py with slangc (pinned
// release, fetched like other deps) to SPIR-V + reflection JSON; the
// runtime consumes the SPIR-V + generated tables only (DESIGN
// §8.2-8.3), never the source.
//
// The triangle needs no vertex buffer: vertMain expands the vertex id
// into a screen-space triangle covering the viewport center but not
// the corners — the golden-image test then verifies geometry AND that
// the clear color survives outside the triangle. M1's mesh_pbr pass
// replaces this with real vertex input; the pass/variant/reflection
// plumbing stays.
//
// SV_VulkanVertexID, NOT SV_VertexID (trap — do not "simplify" back):
// for the SPIR-V target Slang lowers SV_VertexID to
// gl_VertexIndex - gl_BaseVertex (HLSL semantics), which drags in the
// BaseVertex builtin + the DrawParameters SPIR-V capability — and
// lavapipe segfaults compiling that (M0-T9, bisected). SV_VulkanVertexID
// is the documented SPIR-V-target spelling: raw gl_VertexIndex, Shader
// capability only. Identical values here anyway (base vertex is always
// 0; the engine never draws with a base vertex offset in M0).
//
// One uniform buffer (explicit set 0 / binding 0 via vk::binding so the
// reflection JSON is stable and warning-free — the engine is Vulkan-only,
// so no D3D register() syntax): the fragment color. std140 layout is
// enforced by the generated table (render_bindings.goose); the struct is
// 16 bytes — one vec4, no padding needed yet, but the generator emits
// paddings from here on.

struct TriangleUniforms {
    float4 color; // fragment color (linear; the swapchain format decides
                  // whether sRGB encoding happens on present)
};

[[vk::binding(0, 0)]]
ConstantBuffer<TriangleUniforms> uniforms;

[shader("vertex")]
float4 vertMain(uint vid : SV_VulkanVertexID) : SV_Position {
    // vid 0 -> (-1,+1), 1 -> (+1,+1), 2 -> (0,-1): an upright triangle
    // (apex at top-center of the screen) covering the viewport center but
    // not the corners — the golden-image test verifies geometry AND that
    // the clear color survives outside the triangle.
    //
    // Vulkan NDC trap (do not "fix" the signs back): unlike OpenGL, NDC
    // y = -1 is the TOP of the framebuffer (Vulkan framebuffer space has
    // y pointing down; the viewport transform maps y=-1 -> row 0). The
    // first draft used GL-convention coords and came out upside down —
    // the flat edge landed on the top edge and painted the top-left
    // corner the test expects to stay clear.
    float2 p;
    if (vid == 0u)      p = float2(-1.0,  1.0);
    else if (vid == 1u) p = float2( 1.0,  1.0);
    else                p = float2( 0.0, -1.0);
    return float4(p, 0.0, 1.0);
}

[shader("fragment")]
float4 fragMain() : SV_Target {
    return uniforms.color;
}
