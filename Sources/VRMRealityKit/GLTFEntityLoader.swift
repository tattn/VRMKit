#if canImport(RealityKit)
import Foundation
import RealityKit
import VRMKit
import VRMKitRuntime

/// Loads a plain glTF / GLB document into a RealityKit entity graph.
///
/// One loader holds one document. Each load builds a new entity graph, reusing the meshes,
/// materials and textures earlier loads resolved.
@available(iOS 18.0, macOS 15.0, visionOS 2.0, *)
@MainActor
public final class GLTFEntityLoader {
    public let document: GLTFDocument
    /// The material shaders this loader consults, in order. Materials no shader claims
    /// render through the built-in Unlit / PBR path; pass `[]` to use it everywhere.
    public let shaders: [any GLTFMaterialShader]

    let resources: GLTFResourceCache
    private let queue = GLTFLoadQueue()
    var gltf: GLTF { document.gltf }

    /// MToon for materials that carry MToon data. Computed so every loader gets its own
    /// shader instances.
    public static var defaultShaders: [any GLTFMaterialShader] { [MToonShader()] }

    /// The largest side a texture keeps, or nil to upload every image as authored.
    ///
    /// A limit trades sharpness for GPU memory: a 4096x4096 RGBA image costs about 85 MB
    /// with its mipmaps.
    public let maxTextureDimension: Int?

    /// Where the rendered pixels are read, which decides the numbers glTF colors render
    /// with. `.displayP3` suits `RealityView` and `ARView`; pass `.sRGB` for a
    /// `RealityRenderer` whose output texture is read as sRGB.
    public let outputColorSpace: GLTFOutputColorSpace

    /// Whether the materials compensate for RealityKit's tone mapping so their colors come out
    /// as authored, as a `RealityView` needs: MToon pre-inverts the tone curve and Unlit opts
    /// out of it. RealityKit's opt-out pre-inverts the curve even when the camera does not
    /// apply it, so pass `false` for a `RealityRenderer` with `cameraSettings.isToneMappingEnabled` off.
    public let compensatesToneMapping: Bool

    /// When a load builds what RealityKit draws with. `.onDemand` suits an app drawing the
    /// model with a renderer of its own, which builds them only if it falls back to RealityKit.
    public let renderResources: GLTFRenderResources

    public init(document: GLTFDocument,
                shaders: [any GLTFMaterialShader] = GLTFEntityLoader.defaultShaders,
                maxTextureDimension: Int? = nil,
                outputColorSpace: GLTFOutputColorSpace = .displayP3,
                compensatesToneMapping: Bool = true,
                renderResources: GLTFRenderResources = .immediate) {
        self.document = document
        self.shaders = shaders
        self.maxTextureDimension = maxTextureDimension
        self.outputColorSpace = outputColorSpace
        self.compensatesToneMapping = compensatesToneMapping
        self.renderResources = renderResources
        self.resources = GLTFResourceCache(document: document,
                                           shaders: shaders,
                                           maxTextureDimension: maxTextureDimension,
                                           outputColorSpace: outputColorSpace,
                                           compensatesToneMapping: compensatesToneMapping)
    }

    /// Loads a `.glb` / `.gltf` file. External resources resolve relative to its directory.
    /// The file stays mapped as `GLTFDocument(withURL:)` maps it, so replace it rather than
    /// rewrite it in place while what this loader builds is alive.
    public convenience init(withURL url: URL,
                            shaders: [any GLTFMaterialShader] = GLTFEntityLoader.defaultShaders,
                            maxTextureDimension: Int? = nil,
                            outputColorSpace: GLTFOutputColorSpace = .displayP3,
                            compensatesToneMapping: Bool = true,
                            renderResources: GLTFRenderResources = .immediate) throws {
        self.init(document: try GLTFDocument(withURL: url), shaders: shaders,
                  maxTextureDimension: maxTextureDimension, outputColorSpace: outputColorSpace,
                  compensatesToneMapping: compensatesToneMapping, renderResources: renderResources)
    }

    /// Loads a bundled glTF resource.
    public convenience init(named: String,
                            shaders: [any GLTFMaterialShader] = GLTFEntityLoader.defaultShaders,
                            maxTextureDimension: Int? = nil,
                            outputColorSpace: GLTFOutputColorSpace = .displayP3,
                            compensatesToneMapping: Bool = true,
                            renderResources: GLTFRenderResources = .immediate) throws {
        self.init(document: try GLTFDocument(named: named), shaders: shaders,
                  maxTextureDimension: maxTextureDimension, outputColorSpace: outputColorSpace,
                  compensatesToneMapping: compensatesToneMapping, renderResources: renderResources)
    }

    /// Loads in-memory glTF data, resolving external resources against `rootDirectory`.
    public convenience init(withData data: Data,
                            rootDirectory: URL? = nil,
                            shaders: [any GLTFMaterialShader] = GLTFEntityLoader.defaultShaders,
                            maxTextureDimension: Int? = nil,
                            outputColorSpace: GLTFOutputColorSpace = .displayP3,
                            compensatesToneMapping: Bool = true,
                            renderResources: GLTFRenderResources = .immediate) throws {
        self.init(document: try GLTFDocument(data: data, rootDirectory: rootDirectory),
                  shaders: shaders, maxTextureDimension: maxTextureDimension, outputColorSpace: outputColorSpace,
                  compensatesToneMapping: compensatesToneMapping, renderResources: renderResources)
    }

    /// glTF extensions this loader implements, to satisfy `extensionsRequired`.
    public var supportedRequiredExtensions: Set<String> {
        resources.supportedRequiredExtensions
    }

    /// Takes the textures `other` made from the images both models store as the same bytes, so
    /// that loading an edited model again decodes and uploads only the images the edit changed.
    ///
    /// Call it before loading. Nothing is taken from a loader of another ``maxTextureDimension``
    /// or ``outputColorSpace``, whose textures hold other pixels.
    public func reuseTextures(from other: GLTFEntityLoader) async {
        await resources.reuseTextures(from: other.resources)
    }

    /// Loads the document's default scene.
    ///
    /// - Throws: when the glTF holds several scenes and names no default one.
    ///   Pick one with ``loadEntity(withSceneIndex:)``.
    public func loadEntity() async throws -> GLTFEntity {
        try await loadEntity(withSceneIndex: gltf.defaultSceneIndex())
    }

    /// Loads one scene of the glTF as its own entity graph.
    ///
    /// Loads run one at a time, so a second call waits rather than discarding the first
    /// one's work. A call cancelled while it waits gives up its place there and then.
    public func loadEntity(withSceneIndex index: Int) async throws -> GLTFEntity {
        try await queue.run {
            let root = GLTFEntity(document: document, sceneIndex: index, outputColorSpace: outputColorSpace)
            _ = try await resources.build(into: root, renderResources: renderResources, queue: queue)
            try root.setUpInstance(asset: try resources.asset(sceneIndex: index))
            root.invalidateSkinPose()
            root.flushDeformation()
            return root
        }
    }
}

@available(iOS 18.0, macOS 15.0, visionOS 2.0, *)
extension GLTFResourceCache {
    /// Builds the scene `root` names into it. An ``GLTFRenderResources/onDemand`` build leaves
    /// `root` what building its render resources later takes, sharing this cache and `queue`
    /// with the loads.
    func build(into root: GLTFEntity,
               renderResources: GLTFRenderResources,
               queue: GLTFLoadQueue) async throws -> (GLTFSceneBuilder, GLTFSceneBuilder.BuiltScene) {
        let builder = GLTFSceneBuilder(resources: self, root: root, buildsRenderResources: renderResources == .immediate)
        try builder.validateDocument()
        let started = ContinuousClock.now
        try await builder.prepare()
        let buildStarted = ContinuousClock.now
        let built = try builder.build()
        if renderResources == .onDemand {
            root.deferRenderResources(GLTFDeferredRenderResources(resources: self, queue: queue,
                                                                  meshes: builder.deferredMeshes))
        }
        log("Built scene \(root.sceneIndex)", of: builder, started: started, buildStarted: buildStarted)
        return (builder, built)
    }

    /// Builds what RealityKit draws `root` with, for the meshes its load deferred.
    func buildRenderResources(of root: GLTFEntity,
                              meshes: [GLTFSceneBuilder.DeferredMesh]) async throws -> GLTFSceneBuilder.BuiltScene {
        let builder = GLTFSceneBuilder(resources: self, root: root)
        let started = ContinuousClock.now
        try await builder.prepareRenderResources()
        let buildStarted = ContinuousClock.now
        let built = try builder.build(meshes)
        log("Built the render resources of scene \(root.sceneIndex)", of: builder, started: started, buildStarted: buildStarted)
        return built
    }

    private func log(_ subject: String, of builder: GLTFSceneBuilder, started: ContinuousClock.Instant,
                     buildStarted: ContinuousClock.Instant) {
        let timings = builder.timings
        Self.gltfLogger.info("""
            \(subject, privacy: .public) in \(ContinuousClock.now - started, privacy: .public): \
            prepare geometry \(timings.prepareGeometry, privacy: .public), \
            prepare textures \(timings.prepareTextures, privacy: .public) \
            (uploads \(timings.textureUploads, privacy: .public)), \
            cutout coverage \(timings.cutoutCoverage, privacy: .public), \
            build \(ContinuousClock.now - buildStarted, privacy: .public) \
            (materials \(timings.materials, privacy: .public) x\(timings.materialCount, privacy: .public), \
            meshes \(timings.meshResources, privacy: .public) x\(timings.meshResourceCount, privacy: .public), \
            late textures \(timings.textureResources, privacy: .public) x\(timings.textureResourceCount, privacy: .public))
            """)
    }
}
#endif
