#ifndef MTOON_SAMPLING_H
#define MTOON_SAMPLING_H

#include <metal_stdlib>

using namespace metal;

// How an MToon texture is sampled, free of RealityKit: glTF's wrap and filter modes applied
// to one repeating sampler, and the UV space the samples are taken in.

// Metal allows at most 16 constant samplers per entry point, shared with the shaders
// RealityKit generates, and exceeding it only shows at runtime as a pipeline that never
// builds (one sampler per addressing mode broke the outline's depth-only pass on iPhone).
// So every texture uses this one repeating sampler, and glTF's wrap and filter modes are
// applied to the coordinate and the sample instead.
constexpr sampler mtoonTextureSampler(coord::normalized,
                                      address::repeat,
                                      mag_filter::linear, min_filter::linear, mip_filter::linear);

// The LOD a sample resolves to, clamped to the texture's mip range. Specialized rather
// than branched so the derivative instructions stay out of the vertex stage.
//
// Computed by hand because calculate_clamped_lod crashes the on-device Metal compiler
// (iOS 27.0, iPhone 17 Pro), leaving RealityKit drawing its fallback. Without
// anisotropy this matches what the query gives.
template <bool ImplicitLOD>
struct MToonSampledLOD {
    static float of(texture2d<half> texture, float2 uv);
};

template <>
struct MToonSampledLOD<true> {
    static float of(texture2d<half> texture, float2 uv)
    {
        const float2 size = float2(texture.get_width(), texture.get_height());
        const float2 dx = dfdx(uv * size);
        const float2 dy = dfdy(uv * size);
        const float footprint = max(dot(dx, dx), dot(dy, dy));
        const float lod = 0.5 * log2(max(footprint, 1e-8));
        return clamp(lod, 0.0, float(texture.get_num_mip_levels()) - 1.0);
    }
};

template <>
struct MToonSampledLOD<false> {
    static float of(texture2d<half>, float2)
    {
        return 0.0;
    }
};

// glTF's wrap modes, applied before the repeating sampler. `mode` is
// MToonShader.wrapMode(_:): 0 = repeat, 1 = clamp to edge, 2 = mirrored repeat.
// Clamping to the outer texel centres of the coarsest level sampled (`levelSize`) keeps
// the sampler from filtering across the seam, as clamp_to_edge does. A mirrored
// coordinate is folded into [0, 1] first; its seam neighbour is the edge texel itself,
// so the same clamp reproduces mirrored_repeat.
inline float mtoonWrappedCoordinate(float coordinate, int mode, float levelSize)
{
    if (mode == 0) {
        return coordinate;
    }
    float folded = coordinate;
    if (mode == 2) {
        const float period = coordinate - 2.0 * floor(coordinate * 0.5);
        folded = 1.0 - abs(period - 1.0);
    }
    const float halfTexel = 0.5 / max(levelSize, 1.0);
    return clamp(folded, halfTexel, 1.0 - halfTexel);
}

// One texture sample with glTF's wrap and filter modes applied. The sampler
// parameter row is (wrapS, wrapT, filterIndex, 0), where filterIndex is
// MToonSamplerFilter.index on the Swift side:
// (magnification * 2 + minification) * 3 + mip, with the texel filters
// 0 = linear, 1 = nearest and the mip filter 0 = none, 1 = nearest, 2 = linear.
template <bool ImplicitLOD>
inline half4 mtoonWrappedSample(texture2d<half> texture, float2 uv, half4 samplerParameters)
{
    const int wrapS = int(float(samplerParameters.x) + 0.5);
    const int wrapT = int(float(samplerParameters.y) + 0.5);
    const int filterIndex = int(float(samplerParameters.z) + 0.5);
    const int mipFilter = filterIndex % 3;
    const bool nearestMinification = (filterIndex / 3) % 2 != 0;
    const bool nearestMagnification = filterIndex / 6 != 0;

    // The LOD comes from the unwrapped coordinate: folding flips the derivatives but
    // not their size, and the sample takes the level explicitly.
    const float sampledLod = MToonSampledLOD<ImplicitLOD>::of(texture, uv);
    const float lod = mipFilter == 0 ? 0.0 : (mipFilter == 1 ? round(sampledLod) : sampledLod);
    const bool nearest = sampledLod > 0.0 ? nearestMinification : nearestMagnification;

    // A blended sample touches the level above the fractional LOD as well, and
    // its texels are the larger ones, so its size sets the clamp.
    const uint coarsestLevel = uint(ceil(lod));
    const float2 coarsestSize = float2(texture.get_width(coarsestLevel), texture.get_height(coarsestLevel));
    float2 sampleUV = float2(mtoonWrappedCoordinate(uv.x, wrapS, coarsestSize.x),
                             mtoonWrappedCoordinate(uv.y, wrapT, coarsestSize.y));
    if (nearest) {
        // A linear sampler returns one texel exactly when the coordinate sits at
        // that texel's centre, so NEAREST costs a coordinate snap instead of a
        // sampler of its own. It is approximate only where two levels are blended.
        const float2 levelSize = float2(texture.get_width(uint(lod)), texture.get_height(uint(lod)));
        sampleUV = (floor(sampleUV * levelSize) + 0.5) / levelSize;
    }
    return texture.sample(mtoonTextureSampler, sampleUV, level(lod));
}

// Fragment-stage sampling: the LOD comes from the screen-space derivatives.
inline half4 mtoonSample(texture2d<half> texture, float2 uv, half4 samplerParameters)
{
    return mtoonWrappedSample<true>(texture, uv, samplerParameters);
}

// Vertex-stage sampling for the geometry modifier, which has no derivatives.
inline half4 mtoonVertexSample(texture2d<half> texture, float2 uv, half4 samplerParameters)
{
    return mtoonWrappedSample<false>(texture, uv, samplerParameters);
}

// Converts the mesh UV (v up, as RealityKit reads it) into the glTF UV space that
// KHR_texture_transform, MToon UV animation and Metal sampling share (v down).
// Runs before any UV math, which is defined in glTF UV space.
inline float2 mtoonTextureUV(float2 uv)
{
    return float2(uv.x, 1.0 - uv.y);
}

inline float2 mtoonTransformedUV(float2 uv, half4 uvTransform, half4 uvTransformRotation)
{
    float2 transformed = uv * float2(uvTransform.xy);
    float c = float(uvTransformRotation.x);
    float s = float(uvTransformRotation.y);
    transformed = float2(transformed.x * c - transformed.y * s,
                         transformed.x * s + transformed.y * c);
    return transformed + float2(uvTransform.zw);
}

#endif
