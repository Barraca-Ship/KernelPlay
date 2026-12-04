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

// mode: 0 none, 1 scanlines, 2 CRT, 3 LCD grid. Mirrors `FilterUniforms` in MetalVideoRenderer.swift.
struct KPFilterUniforms {
    uint mode;
    float2 sourceSize;
    float2 outputSize;
};

fragment float4 kp_video_fragment(
    KPVertexOut in [[stage_in]],
    texture2d<float> frameTexture [[texture(0)]],
    sampler frameSampler [[sampler(0)]],
    constant KPFilterUniforms& fx [[buffer(0)]]
) {
    float2 uv = in.texCoord;
    float2 centered = uv - 0.5;
    float radius = dot(centered, centered);

    if (fx.mode == 2u) {
        // Slight tube curvature; outside the bent screen is black.
        uv = uv + centered * radius * 0.12;
        if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0) {
            return float4(0.0, 0.0, 0.0, 1.0);
        }
    }

    float3 color = frameTexture.sample(frameSampler, uv).rgb;

    // Effects need several screen pixels per game pixel, else they only add moire.
    float pixelsPerRow = fx.outputSize.y / max(fx.sourceSize.y, 1.0);

    if ((fx.mode == 1u || fx.mode == 2u) && pixelsPerRow >= 2.0) {
        float d = fract(uv.y * fx.sourceSize.y) - 0.5;
        float strength = fx.mode == 1u ? 0.5 : 0.4;
        color *= 1.0 - strength * (4.0 * d * d);
    }

    if (fx.mode == 2u) {
        // Aperture grille + vignette, then brightness compensation.
        uint column = uint(in.position.x) % 3u;
        float3 mask = float3(0.82);
        mask[column] = 1.12;
        color *= mask;
        color *= 1.0 - radius * 0.55;
        color *= 1.18;
    } else if (fx.mode == 1u) {
        color *= 1.12;
    } else if (fx.mode == 3u && pixelsPerRow >= 2.0) {
        // Handheld LCD: thin dark grid between game pixels.
        float2 cell = fract(uv * fx.sourceSize);
        float2 edge = smoothstep(0.0, 0.14, cell) * smoothstep(0.0, 0.14, 1.0 - cell);
        color *= mix(0.62, 1.0, edge.x * edge.y);
        color *= 1.08;
    }

    return float4(saturate(color), 1.0);
}
