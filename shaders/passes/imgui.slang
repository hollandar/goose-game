// imgui.slang — M6-T1 (R-EDIT-14, ADR-09): the Dear ImGui overlay pass.
//
// ImGui's draw data rides the engine's frame graph (DESIGN §15.1): the
// eng_imgui_* shim exports ImDrawData's vertex/index buffers (screen-
// space pixels, ImGui's 20-byte draw vertex {pos2, uv2, col4}) and
// eng_render_imgui_draw records them through the engine's pipeline +
// descriptor machinery. This shader is the reference backend's shape
// (vendor/imgui/backends/vulkan/glsl_shader.vert + .frag): a push-
// constant pixel->NDC transform in the vertex stage, font-atlas sample
// x vertex color in the fragment stage.
//
// Transform: ImGui positions are framebuffer pixels (y down, origin
// top-left); the push constant carries scale = (2/W, 2/H) and
// translate = (-1, -1), so NDC = pos * scale + translate. Vulkan's NDC
// y grows downward like the framebuffer (post_tonemap.slang's note),
// so no axis flip — ImGui's y-down maps straight through.
//
// Color: the font atlas uploads as RGBA8 UNORM (linear sampling, no sRGB
// decode — ImGui's atlas is premultiplied-coverage glyph data) and the
// vertex color multiplies it; the pipeline's blend (SRC_ALPHA /
// ONE_MINUS_SRC_ALPHA, matching imgui_impl_vulkan's attachment state)
// composites. No color-space handling in this pass: ImGui colors are
// written as packed, like the reference backend — the exact UI color
// path for sRGB swapchains (decode-on-write vs draw-after-tonemap) is
// the editor shell's wiring decision (M6-T2/T3, DESIGN §15.3), not
// this spike's.
//
// Vertex inputs arrive at locations 0..2 in declaration order (pos 0,
// uv 1, col 2) — eng_render_imgui_pipeline_create pins the same
// locations (the mesh_pbr convention). Descriptor set 0: binding 0 the
// font atlas (Texture2D, fragment), binding 1 its sampler.

struct ImguiPush {
    float2 scale;     // (2/W, 2/H) — pixels -> NDC span
    float2 translate; // (-1, -1)  — NDC origin (top-left)
};
[[vk::push_constant]] ConstantBuffer<ImguiPush> pc;

[[vk::binding(0, 0)]] Texture2D font_tex;
[[vk::binding(1, 0)]] SamplerState font_samp;

struct V2F {
    float4 pos : SV_Position;
    float2 uv  : TEXCOORD;
    float4 col : COLOR;
};

V2F vertMain(float2 position, // vertex-buffer location 0 (pixels)
             float2 uv,       // 1
             float4 col) {    // 2 (RGBA8 normalized)
    V2F o;
    o.pos = float4(position * pc.scale + pc.translate, 0.0, 1.0);
    o.uv  = uv;
    o.col = col;
    return o;
}

float4 fragMain(V2F i) : SV_Target {
    return font_tex.Sample(font_samp, i.uv) * i.col;
}