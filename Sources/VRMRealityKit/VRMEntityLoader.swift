#if canImport(RealityKit)
import Foundation
import RealityKit
import VRMKit
import VRMKitRuntime

/// Loads a VRM model into a ``VRMEntity``.
///
/// The glTF rendering is ``GLTFEntityLoader``'s; this loader adds the VRM layers on top:
/// humanoid, expressions, first person, node constraints, spring bones and look-at.
@available(iOS 18.0, macOS 15.0, visionOS 2.0, *)
@MainActor
public final class VRMEntityLoader {
    public let vrm: VRM
    public var document: GLTFDocument { vrm.document }
    /// See ``GLTFEntityLoader/shaders``.
    public let shaders: [any GLTFMaterialShader]

    let resources: GLTFResourceCache
    private let queue = GLTFLoadQueue()
    var gltf: GLTF { vrm.document.gltf }

    /// See ``GLTFEntityLoader/maxTextureDimension``.
    public let maxTextureDimension: Int?

    /// See ``GLTFEntityLoader/outputColorSpace``.
    public let outputColorSpace: GLTFOutputColorSpace

    /// See ``GLTFEntityLoader/compensatesToneMapping``.
    public let compensatesToneMapping: Bool

    /// See ``GLTFAsset/load(vrm:preparesFirstPerson:additions:decidesCutoutCoverage:)``.
    public let preparesFirstPerson: Bool

    /// See ``GLTFAsset/load(vrm:preparesFirstPerson:additions:decidesCutoutCoverage:)``.
    public let additions: VRMAssetAdditions?

    /// See ``GLTFEntityLoader/renderResources``.
    public let renderResources: GLTFRenderResources

    public init(vrm: VRM,
                shaders: [any GLTFMaterialShader] = GLTFEntityLoader.defaultShaders,
                maxTextureDimension: Int? = nil,
                outputColorSpace: GLTFOutputColorSpace = .displayP3,
                compensatesToneMapping: Bool = true,
                preparesFirstPerson: Bool = true,
                additions: VRMAssetAdditions? = nil,
                renderResources: GLTFRenderResources = .immediate) {
        self.vrm = vrm
        self.shaders = shaders
        self.maxTextureDimension = maxTextureDimension
        self.outputColorSpace = outputColorSpace
        self.compensatesToneMapping = compensatesToneMapping
        self.preparesFirstPerson = preparesFirstPerson
        self.additions = additions
        self.renderResources = renderResources
        self.resources = GLTFResourceCache(document: vrm.document,
                                           shaders: shaders,
                                           profile: VRMAssetProfile(vrm: vrm, preparesFirstPerson: preparesFirstPerson,
                                                                    additions: additions),
                                           materialFallback: Self.fallbackMaterial,
                                           maxTextureDimension: maxTextureDimension,
                                           outputColorSpace: outputColorSpace,
                                           compensatesToneMapping: compensatesToneMapping)
    }

    /// Unlike a plain glTF, a VRM whose material this renderer cannot shade still renders,
    /// with the default material in its place; only the shading falls back.
    private static func fallbackMaterial(for context: GLTFMaterialShaderContext,
                                         error: any Error) -> GLTFShadedMaterial? {
        GLTFResourceCache.gltfLogger.error("Failed to build the material \(context.materialIndex, privacy: .public); falling back to the default material: \(String(describing: error), privacy: .public)")
        return GLTFShadedMaterial(material: GLTFSceneBuilder.defaultMaterial())
    }

    /// Loads a VRM from a file URL. External resources resolve relative to its directory.
    /// The file stays mapped as `GLTFDocument(withURL:)` maps it, so replace it rather than
    /// rewrite it in place while what this loader builds is alive.
    public convenience init(withURL url: URL,
                            shaders: [any GLTFMaterialShader] = GLTFEntityLoader.defaultShaders,
                            maxTextureDimension: Int? = nil,
                            outputColorSpace: GLTFOutputColorSpace = .displayP3,
                            compensatesToneMapping: Bool = true,
                            preparesFirstPerson: Bool = true,
                            additions: VRMAssetAdditions? = nil,
                            renderResources: GLTFRenderResources = .immediate) throws {
        self.init(vrm: try VRM(withURL: url), shaders: shaders, maxTextureDimension: maxTextureDimension,
                  outputColorSpace: outputColorSpace,
                  compensatesToneMapping: compensatesToneMapping,
                  preparesFirstPerson: preparesFirstPerson,
                  additions: additions,
                  renderResources: renderResources)
    }

    /// Loads a bundled VRM resource.
    public convenience init(named: String,
                            shaders: [any GLTFMaterialShader] = GLTFEntityLoader.defaultShaders,
                            maxTextureDimension: Int? = nil,
                            outputColorSpace: GLTFOutputColorSpace = .displayP3,
                            compensatesToneMapping: Bool = true,
                            preparesFirstPerson: Bool = true,
                            additions: VRMAssetAdditions? = nil,
                            renderResources: GLTFRenderResources = .immediate) throws {
        self.init(vrm: try VRM(named: named), shaders: shaders, maxTextureDimension: maxTextureDimension,
                  outputColorSpace: outputColorSpace,
                  compensatesToneMapping: compensatesToneMapping,
                  preparesFirstPerson: preparesFirstPerson,
                  additions: additions,
                  renderResources: renderResources)
    }

    /// Loads a VRM from in-memory data, resolving external resources against `rootDirectory`.
    public convenience init(withData data: Data,
                            rootDirectory: URL? = nil,
                            shaders: [any GLTFMaterialShader] = GLTFEntityLoader.defaultShaders,
                            maxTextureDimension: Int? = nil,
                            outputColorSpace: GLTFOutputColorSpace = .displayP3,
                            compensatesToneMapping: Bool = true,
                            preparesFirstPerson: Bool = true,
                            additions: VRMAssetAdditions? = nil,
                            renderResources: GLTFRenderResources = .immediate) throws {
        self.init(vrm: try VRM(data: data, rootDirectory: rootDirectory), shaders: shaders,
                  maxTextureDimension: maxTextureDimension, outputColorSpace: outputColorSpace,
                  compensatesToneMapping: compensatesToneMapping,
                  preparesFirstPerson: preparesFirstPerson,
                  additions: additions,
                  renderResources: renderResources)
    }

    /// The glTF and VRM extensions this loader implements, to satisfy `extensionsRequired`.
    public var supportedRequiredExtensions: Set<String> {
        resources.supportedRequiredExtensions
    }

    /// Loads the model. A VRM is a single avatar, so an unnamed default scene is the one
    /// scene it holds.
    public func loadEntity() async throws -> VRMEntity {
        try await loadEntity(withSceneIndex: gltf.defaultSceneIndex())
    }

    /// Loads one scene of the model as its own entity graph.
    ///
    /// Loads run one at a time, so a second call waits rather than discarding the first
    /// one's work. A call cancelled while it waits gives up its place there and then.
    public func loadEntity(withSceneIndex index: Int) async throws -> VRMEntity {
        try await queue.run {
            let root = VRMEntity(vrm: vrm, document: document, sceneIndex: index, outputColorSpace: outputColorSpace)
            if let name = vrm.name {
                root.name = name
            }
            let (builder, built) = try await resources.build(into: root, renderResources: renderResources, queue: queue)
            try root.setUpInstance(asset: try resources.asset(sceneIndex: index), built: built, builder: builder)
            // Skin bindings are registered mid-build, so the rest pose is only solvable
            // once the graph is complete.
            root.invalidateSkinPose()
            root.flushDeformation()
            return root
        }
    }
}
#endif
