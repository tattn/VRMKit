#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import SIMDCompat
import VRMKit

/// What one scene of a glTF document draws, read without any renderer. Every model built
/// from one asset shares its vertex data, so nothing here changes once it is loaded.
public final class GLTFAsset: Sendable {
    public let document: GLTFDocument
    /// Nil for a plain glTF.
    public let vrm: VRM?
    /// Every expression the model offers: the ones the VRM states, then those added as it was
    /// read (``VRMAssetAdditions``). Empty for a plain glTF.
    public let expressionClips: [VRMExpressionClip]
    public let sceneIndex: Int
    public let rootNodes: [Int]
    /// Every node of the document, by glTF node index.
    public let nodes: [Node]
    /// Every skin of the document, by glTF skin index.
    public let skins: [Skin]
    /// The meshes the scene draws, one per way a node draws a glTF mesh.
    public let meshes: [Mesh]
    /// Which of ``meshes`` each node of the scene that draws a mesh draws.
    public let meshIndicesByNode: [Int: Int]
    /// Every material of the document, by glTF material index.
    public let materials: [GLTFMaterialData]
    /// Every image of the document, by glTF image index.
    public let images: [GLTFImageSource]
    package let hierarchy: GLTFNodeHierarchy

    /// One glTF node at rest.
    public struct Node: Sendable {
        public let name: String
        public let parent: Int?
        public let children: [Int]
        public let restTransform: GLTFNodeTransform
        /// A glTF mesh index, not an index into ``GLTFAsset/meshes``.
        public let mesh: Int?
        public let skin: Int?
        /// The morph weights the node starts at: its own, else its mesh's. Nil for none.
        public let initialMorphWeights: [Float]?
    }

    /// One glTF skin, its joints ordered so that every joint follows its parent.
    public struct Skin: Sendable {
        /// The node of each joint.
        public let joints: [Int]
        /// The joint each joint hangs off, as an index into ``joints``.
        public let parents: [Int?]
        public let inverseBindMatrices: [simd_float4x4]
        /// glTF joint index → its index in ``joints``.
        package let jointIndexRemap: [Int]
    }

    /// One glTF mesh as one node draws it: through a skin or not, and cut for a
    /// first-person camera or not.
    public struct Mesh: Sendable {
        public let name: String
        /// A glTF mesh index.
        public let meshIndex: Int
        public let skinIndex: Int?
        /// Whether the slots carry the triangles a first-person camera draws.
        public let cutsHead: Bool
        public let geometry: GLTFMeshGeometry
        /// The glTF material of each slot of ``geometry``. Nil for a primitive that names
        /// none, which glTF draws with its default material.
        public let materialIndices: [Int?]
    }

    package init(document: GLTFDocument,
                 vrm: VRM?,
                 expressionClips: [VRMExpressionClip],
                 hierarchy: GLTFNodeHierarchy,
                 sceneIndex: Int,
                 rootNodes: [Int],
                 nodes: [Node],
                 skins: [Skin],
                 meshes: [Mesh],
                 meshIndicesByNode: [Int: Int],
                 materials: [GLTFMaterialData],
                 images: [GLTFImageSource]) {
        self.document = document
        self.vrm = vrm
        self.expressionClips = expressionClips
        self.hierarchy = hierarchy
        self.sceneIndex = sceneIndex
        self.rootNodes = rootNodes
        self.nodes = nodes
        self.skins = skins
        self.meshes = meshes
        self.meshIndicesByNode = meshIndicesByNode
        self.materials = materials
        self.images = images
    }

    public func mesh(drawnByNode index: Int) -> Mesh? {
        meshIndicesByNode[index].map { meshes[$0] }
    }

    /// A pose of the nodes at rest, for one model built from the asset to move.
    func makePose() -> GLTFPose {
        GLTFPose(children: nodes.map(\.children), locals: nodes.map(\.restTransform))
    }

    /// The image the texture at `index` reads.
    ///
    /// - Throws: when the texture takes its image from an extension this package does not read.
    public func imageIndex(ofTexture index: Int) throws -> Int {
        try document.gltf.imageIndex(ofTextureAt: index)
    }

    /// How the texture at `index` is sampled. Nil for glTF's defaults.
    public func sampler(ofTexture index: Int) throws -> GLTF.Sampler? {
        guard let samplerIndex = try document.gltf.load(\.textures, at: index).sampler else { return nil }
        return try document.gltf.load(\.samplers, at: samplerIndex)
    }

    /// Reads a plain glTF's scene, its default one unless told otherwise. The vertex data of
    /// its meshes decodes concurrently.
    ///
    /// - Parameter document: the glTF to read.
    /// - Parameter sceneIndex: the scene to read, nil for the default one.
    /// - Parameter cutoutCoverage: how to tell the MASK materials that discard nothing
    ///   (``GLTFMaterialData/resolvedAlphaMode``). A reader that never draws the model can pass
    ///   ``GLTFCutoutCoverageSource/none``.
    /// - Throws: when the glTF holds several scenes, names no default one and none is given,
    ///   or requires an extension this does not read (``GLTFMaterialData``).
    public static func load(document: GLTFDocument, sceneIndex: Int? = nil,
                            cutoutCoverage: GLTFCutoutCoverageSource = .decodingImages) async throws -> GLTFAsset {
        let reader = try GLTFAssetReader(document: document)
        try reader.validateRequiredExtensions(supported: reader.readRequiredExtensions, readsMToon: true)
        return try await reader.asset(sceneIndex: sceneIndex ?? document.gltf.defaultSceneIndex(),
                                      cutoutCoverage: cutoutCoverage)
    }

    /// Reads a VRM's scene, with VRM's morph target sharing.
    ///
    /// - Parameter vrm: the model to read.
    /// - Parameter preparesFirstPerson: whether to cut the head's triangles out of every
    ///   `auto` mesh. The cut walks every skinned vertex, so a renderer that never draws the
    ///   model from its own eyes can skip it; an `auto` mesh then draws whole in
    ///   ``FirstPersonRenderMode/firstPerson`` too.
    /// - Parameter additions: the caller's own morph targets and expressions to add.
    /// - Parameter cutoutCoverage: how to tell the MASK materials that discard nothing
    ///   (``GLTFMaterialData/resolvedAlphaMode``). A reader that never draws the model can pass
    ///   ``GLTFCutoutCoverageSource/none``.
    /// - Throws: when the VRM requires an extension this does not read, or a spring bone or
    ///   node constraint spec version this does not read.
    public static func load(vrm: VRM, preparesFirstPerson: Bool = true,
                            additions: VRMAssetAdditions? = nil,
                            cutoutCoverage: GLTFCutoutCoverageSource = .decodingImages) async throws -> GLTFAsset {
        let reader = try GLTFAssetReader(document: vrm.document,
                                         profile: VRMAssetProfile(vrm: vrm, preparesFirstPerson: preparesFirstPerson,
                                                                  additions: additions))
        try reader.validateRequiredExtensions(supported: reader.readRequiredExtensions, readsMToon: true)
        return try await reader.asset(sceneIndex: vrm.document.gltf.defaultSceneIndex(),
                                      cutoutCoverage: cutoutCoverage)
    }
}
