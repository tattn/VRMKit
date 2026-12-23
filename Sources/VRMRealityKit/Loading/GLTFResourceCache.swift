#if canImport(RealityKit)
import Foundation
import OSLog
import RealityKit
import VRMKit
import VRMKitRuntime

/// What one document resolves to, for as long as a loader holds it. Everything here derives
/// from the document alone, so a second load of the model reuses it rather than building again.
@available(iOS 18.0, macOS 15.0, visionOS 2.0, *)
@MainActor
final class GLTFResourceCache {
    let document: GLTFDocument
    var gltf: GLTF { document.gltf }
    /// The material shaders a load consults, in order.
    let shaders: [any GLTFMaterialShader]
    /// What reading the document as a VRM adds. Nil for a plain glTF.
    let profile: VRMAssetProfile?
    /// What to render a material the shader chain could not build as, or nil to fail the
    /// load with the shader's error.
    let materialFallback: (@MainActor (GLTFMaterialShaderContext, any Error) -> GLTFShadedMaterial?)?
    let maxTextureDimension: Int?
    let outputColorSpace: GLTFOutputColorSpace
    let compensatesToneMapping: Bool

    static let gltfLogger = Logger(subsystem: "com.github.tattn.VRMKit", category: "glTF")

    init(document: GLTFDocument,
         shaders: [any GLTFMaterialShader],
         profile: VRMAssetProfile? = nil,
         materialFallback: (@MainActor (GLTFMaterialShaderContext, any Error) -> GLTFShadedMaterial?)? = nil,
         maxTextureDimension: Int? = nil,
         outputColorSpace: GLTFOutputColorSpace = .displayP3,
         compensatesToneMapping: Bool = true) {
        self.document = document
        self.shaders = shaders
        self.profile = profile
        self.materialFallback = materialFallback
        self.maxTextureDimension = maxTextureDimension
        self.outputColorSpace = outputColorSpace
        self.compensatesToneMapping = compensatesToneMapping
        self.skeletons = Array(repeating: nil, count: document.gltf.skins.count)
        self.materials = Array(repeating: nil, count: document.gltf.materials.count)
    }

    // MARK: - Structure

    private var assetReader: GLTFAssetReader?

    /// What reads the document into an asset, with the node graph and skins validated as
    /// it is made. Kept once made: an immutable document does not grow a second answer.
    func reader() throws -> GLTFAssetReader {
        if let assetReader { return assetReader }
        let reader = try GLTFAssetReader(document: document, profile: profile)
        assetReader = reader
        return reader
    }

    func nodeHierarchy() throws -> GLTFNodeHierarchy {
        try reader().hierarchy
    }

    private var assets: [Int: GLTFAsset] = [:]

    /// The scene at `sceneIndex` read into an asset, from the meshes its build read and with
    /// the cutouts its materials were found to draw opaque.
    func asset(sceneIndex: Int) throws -> GLTFAsset {
        if let asset = assets[sceneIndex] { return asset }
        let asset = try reader().asset(sceneIndex: sceneIndex, meshes: assetMeshes,
                                       cutoutsDrawnOpaque: Set(cutoutsDrawnOpaque.filter(\.value).keys))
        assets[sceneIndex] = asset
        return asset
    }

    /// glTF extensions this renderer implements, to satisfy `extensionsRequired`: the
    /// built-in ones (ImageIO decodes WebP, and the decode reads quantized attributes as
    /// floats), plus whatever the shader chain and the profile claim.
    var supportedRequiredExtensions: Set<String> {
        var extensions: Set<String> = [GLTFExtension.materialsUnlit.rawValue,
                                       GLTFExtension.textureTransform.rawValue,
                                       GLTFExtension.textureWebP.rawValue,
                                       GLTFExtension.meshQuantization.rawValue]
        for shader in shaders {
            extensions.formUnion(shader.supportedRequiredExtensions)
        }
        return extensions.union(profile?.supportedRequiredExtensions ?? [])
    }

    /// Whether the document declares itself undrawable without `name`, which tells a
    /// shader to fail a material rather than approximate it.
    func enforcesRequiredExtension(_ name: String) -> Bool {
        gltf.extensionsRequired.contains(name)
    }

    // MARK: - Meshes and skins

    /// The vertex data of every mesh a load has read, by how a node draws it.
    var assetMeshes: [GLTFAssetReader.MeshKey: GLTFAssetReader.BuiltMesh] = [:]

    /// ``assetMeshes`` laid out for the GPU by the prepare pass, until the template made
    /// from each takes it.
    var meshVertices: [GLTFAssetReader.MeshKey: GLTFMeshVertices] = [:]

    /// Meshes built once and cloned per node, by every load of the document.
    var meshTemplates: [GLTFAssetReader.MeshKey: Entity] = [:]

    /// Each glTF skin's joints, parents first, as RealityKit poses them.
    var skeletons: [MeshResource.Skeleton?]

    // MARK: - Materials and textures

    /// One glTF material resolved through the shader chain: what it renders as.
    var materials: [GLTFShadedMaterial?]
    var mtoonResolutionCache: [Int: MToonMaterialDescriptor.Resolution] = [:]
    /// Whether each MASK material draws opaque, its cutout discarding nothing
    /// (``GLTFSceneBuilder/drawsCutoutOpaque(materialIndex:)``).
    var cutoutsDrawnOpaque: [Int: Bool] = [:]
    /// The texels of each base color image that a MASK material cuts out.
    var cutoutMasks: [GLTFCutoutCoverage.MaskRequest: GLTFCutoutMask] = [:]

    /// One glTF image decoded for one semantic: RealityKit bakes the semantic into the
    /// resource, so an image read as color and as a normal map is two.
    struct ImageTextureKey: Hashable {
        let imageIndex: Int
        let semantic: TextureResource.Semantic
    }

    var textureCache: [ImageTextureKey: TextureResource] = [:]
    /// Metal and roughness split out of one image's channels.
    var metallicRoughnessCache: [Int: (metal: TextureResource, rough: TextureResource)] = [:]
    var bakedTextureCache: [GLTFBakedImageKey: TextureResource] = [:]
    /// The texture MToon's single-channel maps are read from, keyed by the images its red,
    /// green and blue channels come from.
    var mtoonMaskCache: [[Int?]: TextureResource] = [:]
    /// The images whose textures came from another loader, which the prepare pass leaves
    /// undecoded. A texture they still lack is made when a material asks for it.
    private(set) var reusedImages: Set<Int> = []
    /// Keyed by glTF sampler index; nil is the texture that names no sampler.
    var samplerCache: [Int?: MaterialParameters.Texture.Sampler] = [:]

    /// Takes what `other` made of the images both documents store as the same bytes.
    func reuseTextures(from other: GLTFResourceCache) async {
        // Either one changes the pixels a texture is made from.
        guard other.maxTextureDimension == maxTextureDimension, other.outputColorSpace == outputColorSpace else { return }
        let sources = await Self.sameImages(in: document, as: other.texturedImages, of: other.document)
        for (image, source) in sources {
            for (key, texture) in other.textureCache where key.imageIndex == source {
                textureCache[.init(imageIndex: image, semantic: key.semantic)] = texture
            }
            for (key, texture) in other.bakedTextureCache where key.imageIndex == source {
                bakedTextureCache[.init(imageIndex: image, bake: key.bake)] = texture
            }
            for (key, mask) in other.cutoutMasks where key.imageIndex == source {
                cutoutMasks[.init(imageIndex: image, alphaThreshold: key.alphaThreshold)] = mask
            }
            metallicRoughnessCache[image] = other.metallicRoughnessCache[source]
        }
        let images = Dictionary(sources.map { ($1, $0) }) { min($0, $1) }
        for (key, texture) in other.mtoonMaskCache where key.allSatisfy({ $0.map { images[$0] != nil } ?? true }) {
            mtoonMaskCache[key.map { $0.flatMap { images[$0] } }] = texture
        }
        reusedImages.formUnion(sources.keys)
    }

    /// The images a texture was made from.
    private var texturedImages: Set<Int> {
        Set(textureCache.keys.map(\.imageIndex))
            .union(bakedTextureCache.keys.map(\.imageIndex))
            .union(metallicRoughnessCache.keys)
            .union(mtoonMaskCache.keys.joined().compactMap { $0 })
    }

    /// The image of `other` among `candidates` holding the same bytes as each image of
    /// `document` that has one, by the index in `document`.
    @concurrent
    private nonisolated static func sameImages(in document: GLTFDocument, as candidates: Set<Int>,
                                               of other: GLTFDocument) async -> [Int: Int] {
        let stored = candidates.sorted().compactMap { index in
            (try? other.imageData(at: index)).map { (index: index, data: $0) }
        }
        var same: [Int: Int] = [:]
        for index in document.gltf.images.indices {
            guard let data = try? document.imageData(at: index) else { continue }
            same[index] = stored.first { $0.data == data }?.index
        }
        return same
    }

    // MARK: - Logging

    private var loggedLimitations: Set<String> = []

    /// Logs a limitation warning once per document, deduplicated by `key`.
    func logOnce(_ key: String, _ message: @autoclosure () -> String) {
        guard loggedLimitations.insert(key).inserted else { return }
        let text = message()
        Self.gltfLogger.warning("\(text, privacy: .public)")
    }
}

/// Reads one of the arrays a document indexes, refusing an index it does not hold.
func loadCached<T>(_ values: [T], at index: Int, of subject: String) throws -> T {
    guard values.indices.contains(index) else {
        throw VRMError._dataInconsistent(
            "\(subject) \(index) is not one of the document's \(values.count)"
        )
    }
    return values[index]
}
#endif
