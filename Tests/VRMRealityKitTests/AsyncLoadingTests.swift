#if canImport(RealityKit)
import Foundation
import RealityKit
import Testing
import VRMKit
import VRMTestSupport
@testable import VRMRealityKit

/// Loading a model without blocking the caller. The vertex data is conditioned
/// off the actor the entity graph is built on, so what comes back has to be the
/// same model either way.
@Suite
@MainActor
struct AsyncLoadingTests {
    /// A load that was cancelled stops reading vertices rather than finishing
    /// the model it was told to stop building.
    @Test
    func testACancelledLoadStopsBeforeItBuildsAnything() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        let loader = try VRMEntityLoader(withData: VRMSampleAsset.aliciaSolid.data, shaders: [])

        let load = Task { try await loader.loadEntity() }
        load.cancel()

        await #expect(throws: CancellationError.self) { try await load.value }
        // A cancelled load drops what it prepared with its builder, so the loader stays
        // usable.
        #expect(try await !loader.loadEntity().children.isEmpty)
    }

    /// The texture prepare pass conditions what the scene draws with, as the
    /// geometry one does.
    @Test
    func testPreparingDecodesOnlyTheImagesTheSceneDrawsWith() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        // A second scene drawing none of the document's nodes.
        let loader = try TestSupport.loader(.simpleTexture) { json in
            json["scenes"] = .objects(json.objects("scenes") + [["nodes": .array([])]])
        }

        let empty = loader.builder(sceneIndex: 1)
        try await empty.prepareTextures()
        #expect(empty.prepared.images.isEmpty)

        let drawn = loader.builder(sceneIndex: 0)
        try await drawn.prepareTextures()
        #expect(!drawn.prepared.images.isEmpty)
    }

    /// The prepare pass reports what it cannot decode rather than leaving the
    /// build to find it again.
    @Test
    func testAMalformedPrimitiveFailsTheLoadWhilePreparing() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        let broken = try GLTFSampleAsset.simpleTexture.rewritingJSON { json in
            var meshes = json.objects("meshes")
            var primitives = meshes[0].objects("primitives")
            primitives[0]["indices"] = 999
            meshes[0]["primitives"] = .objects(primitives)
            json["meshes"] = .objects(meshes)
        }
        let loader = try GLTFEntityLoader(withData: broken,
                                          rootDirectory: GLTFSampleAsset.simpleTexture.rootDirectory)

        await #expect(throws: (any Error).self) {
            try await loader.builder(sceneIndex: loader.gltf.defaultSceneIndex()).prepareGeometry()
        }
        await #expect(throws: (any Error).self) { try await loader.loadEntity() }
    }

    /// Preparing reads each mesh once, and the build draws from those vertex arrays rather
    /// than a second copy. A second build clones the first one's mesh templates, so preparing
    /// for it reads no vertex at all.
    @Test
    func testPreparingReadsEveryMeshOfTheSceneOnce() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        let loader = try VRMEntityLoader(withData: VRMSampleAsset.aliciaSolid.data, shaders: [])
        let sceneIndex = loader.gltf.scene ?? 0
        let builder = loader.builder(sceneIndex: sceneIndex)

        try await builder.prepareGeometry()
        let read = loader.resources.assetMeshes
        #expect(!read.isEmpty)

        _ = try builder.build()
        #expect(Set(loader.resources.assetMeshes.keys) == Set(read.keys))
        for (key, template) in loader.resources.meshTemplates {
            let drawn = try #require(template.modelEntitiesInHierarchy.first?
                .components[GLTFMeshTemplateComponent.self]?.source.geometry)
            let asset = try #require(read[key]).mesh.geometry
            #expect(drawn.positions.withUnsafeBufferPointer(\.baseAddress)
                == asset.positions.withUnsafeBufferPointer(\.baseAddress))
        }

        let second = loader.builder(sceneIndex: sceneIndex)
        try await second.prepareGeometry()
        #expect(Set(loader.resources.assetMeshes.keys) == Set(read.keys))
        #expect(!loader.resources.meshTemplates.isEmpty)
    }
}
#endif
