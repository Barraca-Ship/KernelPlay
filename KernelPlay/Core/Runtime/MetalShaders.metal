#include <metal_stdlib>
using namespace metal;

struct KPQuadUniforms {
    float2 scale;
};

struct KPVertexOut {
    float4 position [[position]];
    float2 texCoord;
};

vertex KPVertexOut kp_video_vertex(
    uint vertexID [[vertex_id]],
    constant KPQuadUniforms& uniforms [[buffer(0)]]
) {
    constexpr float2 positions[4] = {
        float2(-1.0,  1.0),
        float2(-1.0, -1.0),
        float2( 1.0,  1.0),
        float2( 1.0, -1.0)
    };
    constexpr float2 texCoords[4] = {
        float2(0.0, 0.0),
        float2(0.0, 1.0),
        float2(1.0, 0.0),
        float2(1.0, 1.0)
    };

    KPVertexOut out;
    out.position = float4(positions[vertexID] * uniforms.scale, 0.0, 1.0);
    out.texCoord = texCoords[vertexID];
    return out;
}

fragment float4 kp_video_fragment(
    KPVertexOut in [[stage_in]],
    texture2d<float> frameTexture [[texture(0)]],
    sampler frameSampler [[sampler(0)]]
) {
    float4 sampleColor = frameTexture.sample(frameSampler, in.texCoord);
    return float4(sampleColor.rgb, 1.0);
}
