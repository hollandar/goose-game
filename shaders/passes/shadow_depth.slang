// shadow_depth.slang — the depth-only shadow pass (M2-T3a/b, R-REN-6).
//
// Renders the shadow casters into the sun's cascaded fit-to-view ortho
// atlas (a D32_SFLOAT texture behind a depth-only render pass —
// eng_render_render_pass_create_depth / framebuffer_create_depth /
// texture_create_depth). M2-T3b: one render pass renders every cascade
// — the CPU pins each cascade's atlas tile with
// eng_render_set_viewport_scissor between draw groups and draws each
// group with that cascade's ShadowFrame bytes (scene::cascade_fit).
// M2-T4 (ADR-12) reuses this pass unchanged for the spot atlas: the
// same depth-only pass shape over a second D32 texture, one draw group
// per spot light's tile with that light's cone-fit ShadowFrame
// (scene::spot_shadow_pack) — the pass is projection-agnostic (the
// ShadowFrame carries any vp; the spot's is a perspective cone fit).
// No color attachment, no fragment output: the pipeline's depth test +
// write (LESS, eng_render_pipeline_mesh's depth state keyed off the
// pass's depth_format) does all the work.
//
// Why it rides the MESH draw path (eng_render_pipeline_mesh /
// eng_render_draw_mesh) instead of a new one: the vertex input, the
// push-constant world matrix and the per-draw descriptor machinery are
// all the mesh path's, and ADR-06's two-uniform-buffer contract
// (material lower binding, frame higher) is satisfied by a stub material
// block here — the depth pass has no material. The frame block is this
// pass's own ShadowFrame (shadow_vp + shadow_params — the same per-
// cascade bytes the PBR SHADOWS variants sample with; the CPU fills
// both from one scene::cascade_fit result, so the two can never
// disagree).
//
// NDC conventions (pinned by triangle.slang's header, shared with the
// PBR SHADOWS sampling): the ortho projection is ZO — depth in [0, 1]
// straight from the clip w-divide — and Vulkan's framebuffer y points
// DOWN (ndc.y = -1 is row 0), so the shadow map needs no y flip anywhere
// between this pass's rasterization and mesh_pbr's sampling.
//
// Vertex input: the engine's fixed mesh format (48-byte interleaved
// {pos3, nrm3, tan4, uv2}, locations 0..3 in declaration order —
// eng_render_pipeline_mesh pins the same). Only position is consumed;
// the rest are declared so the parameter-to-location mapping matches
// every other mesh shader.
//
// Descriptor set 0 bindings (render_bindings reflects them):
//   0 stub material CB (unused — the 2-UB contract's lower slot)
//   1 ShadowFrame CB (vertex stage: shadow_vp)
// Push constant: world matrix (64 B, both stages — the vertex stage
// consumes it; the fragment stage declares nothing).

struct ShadowStub {
    float4 pad; // unused: pipeline_mesh's 2-UB contract (ADR-06) needs
                // the lower binding to exist; the depth pass has no
                // material. draw_mesh still size-checks a 16-byte slice.
};

struct ShadowFrame {
    float4x4 shadow_vp;   // world -> shadow-map clip (the sun's fit-to-
                          // view ortho projection, scene.goose's
                          // shadow_fit)
    float4   shadow_params; // same layout mesh_pbr's SHADOWS variants
                            // sample with (x: texel size, y: slope scale,
                            // z: constant bias m, w: depth per world);
                            // unused here, declared so the CPU-side
                            // ShadowFrame pack is ONE struct for both
                            // pipelines
};

struct WorldPush {
    float4x4 world; // node transform (ADR-04: per-draw, CPU-side)
};

[[vk::binding(0, 0)]] ConstantBuffer<ShadowStub> stub;
[[vk::binding(1, 0)]] ConstantBuffer<ShadowFrame> frame;
[[vk::push_constant]] ConstantBuffer<WorldPush> world;

struct V2S {
    float4 pos : SV_Position;
};

V2S vertMain(
    float3 position, // vertex-buffer location 0 (the only input used)
    float3 nrm,      // 1 — declared, unused (see the header's note)
    float4 tan,      // 2 — declared, unused
    float2 uv) {     // 3 — declared, unused
    V2S o;
    o.pos = mul(frame.shadow_vp, mul(world.world, float4(position, 1.0)));
    return o;
}

// Depth-only: no SV_Target — a color output against the depth-only
// render pass's 0 color attachments is a validation error. The entry
// point exists because eng_render_pipeline_mesh always creates a
// 2-stage pipeline (stageCount 2).
void fragMain() {
}