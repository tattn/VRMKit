#if canImport(RealityKit)
import CoreGraphics
import RealityKit
import VRMKit

/// A glTF factor baked into an image's pixels, for a RealityKit parameter that carries
/// no such factor beside its texture.
@available(iOS 18.0, macOS 15.0, visionOS 2.0, *)
enum GLTFImageBake: Hashable, Sendable {
    /// `normalTexture.scale`
    case normalScale(Float)
    /// `occlusionTexture.strength`
    case occlusionStrength(Float)
    /// The hue of `emissiveFactor`, its brightest channel scaled to 1
    case emissiveTint(SIMD3<Float>)

    var semantic: TextureResource.Semantic {
        switch self {
        case .normalScale: .normal
        // Occlusion is linear data: `.color` would apply an sRGB conversion.
        case .occlusionStrength: .raw
        case .emissiveTint: .color
        }
    }
}

/// One glTF image read through a factor baked into its pixels.
@available(iOS 18.0, macOS 15.0, visionOS 2.0, *)
struct GLTFBakedImageKey: Hashable {
    let imageIndex: Int
    let bake: GLTFImageBake
}

/// What the prepare passes decoded off the actor the entity graph is built on, for the
/// build to turn into mesh and texture resources.
///
/// Each of these is a CPU-side copy of part of the model, so it lives for the one load
/// that decoded it: the resources built from them carry the data on, and holding it any
/// longer would be a second copy of the model.
@available(iOS 18.0, macOS 15.0, visionOS 2.0, *)
struct GLTFPreparedResources {
    var images: [Int: CGImage] = [:]
    var bakedImages: [GLTFBakedImageKey: CGImage] = [:]
    /// Metal and roughness split out of one image's channels.
    var metallicRoughnessImages: [Int: (metal: CGImage, rough: CGImage)] = [:]
}
#endif
