#if canImport(RealityKit)
import Foundation
import RealityKit
import VRMKit
import VRMKitRuntime

@available(iOS 18.0, macOS 15.0, visionOS 2.0, *)
extension GLTFSceneBuilder {
    /// Decodes, off this actor, every drawn mesh no load has read yet; that is the bulk of a
    /// load and touches neither RealityKit nor the scene graph. A mesh with a template is
    /// left out, since the build clones the template.
    func prepareGeometry() async throws {
        let reader = try resources.reader()
        let read = Set(resources.assetMeshes.keys).union(resources.meshTemplates.keys)
        let decoded = try await reader.meshes(for: try drawnMeshes(), excluding: read)
        resources.assetMeshes.merge(decoded) { $1 }
        if buildsRenderResources {
            try await layOutVertices()
        }
    }

    /// Lays out every read mesh no template has taken yet, including those read by a load
    /// that made no render resources.
    func layOutVertices() async throws {
        let pending = resources.assetMeshes.filter {
            resources.meshTemplates[$0.key] == nil && resources.meshVertices[$0.key] == nil
        }
        guard !pending.isEmpty else { return }
        resources.meshVertices.merge(try await Self.layOut(pending)) { $1 }
    }

    @concurrent
    private nonisolated static func layOut(_ meshes: [GLTFAssetReader.MeshKey: GLTFAssetReader.BuiltMesh]) async throws
        -> [GLTFAssetReader.MeshKey: GLTFMeshVertices] {
        try await withThrowingTaskGroup(of: (GLTFAssetReader.MeshKey, GLTFMeshVertices).self) { group in
            for (key, built) in meshes {
                group.addTask {
                    try Task.checkCancellation()
                    return (key, GLTFMeshVertices(built.mesh.geometry))
                }
            }
            var vertices: [GLTFAssetReader.MeshKey: GLTFMeshVertices] = [:]
            for try await (key, laidOut) in group {
                vertices[key] = laidOut
            }
            return vertices
        }
    }

    /// Read on the spot when the prepare pass did not reach it.
    func assetMesh(_ key: GLTFAssetReader.MeshKey, nodeIndex: Int) throws -> GLTFAssetReader.BuiltMesh {
        if let built = resources.assetMeshes[key] { return built }
        let built = try resources.reader().mesh(key, nodeIndex: nodeIndex)
        resources.assetMeshes[key] = built
        return built
    }

    func drawnMeshes() throws -> [GLTFAssetReader.DrawnMesh] {
        try resources.reader().drawnMeshes(sceneIndex: sceneIndex)
    }
}
#endif
