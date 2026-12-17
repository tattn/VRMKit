import SIMDCompat
import VRMKit

/// The world-space rest pose of a glTF node hierarchy. VRM animation retargeting is defined
/// against it: both skeletons rest in T-pose, and their rest orientations re-express one's
/// local rotations in the other.
package struct GLTFRestPose: Sendable {
    private let hierarchy: GLTFNodeHierarchy
    private let worlds: [simd_float4x4]

    /// - Throws: when the nodes describe no hierarchy a model could be built
    ///   from, which a `.vrma` never goes through a scene load to find out.
    package init(nodes: [GLTF.Node]) throws {
        self.init(nodes: nodes, hierarchy: try GLTFNodeHierarchy(nodes: nodes))
    }

    /// - Precondition: `hierarchy` is the one `nodes` describe.
    package init(nodes: [GLTF.Node], hierarchy: GLTFNodeHierarchy) {
        self.hierarchy = hierarchy

        let locals = nodes.map { GLTFNodeTransform(node: $0).matrix }
        var worlds = [simd_float4x4?](repeating: nil, count: nodes.count)
        // The hierarchy is a validated forest, so this recursion terminates.
        func world(at index: Int) -> simd_float4x4 {
            if let cached = worlds[index] { return cached }
            let result = hierarchy.parent(at: index).map { world(at: $0) * locals[index] } ?? locals[index]
            worlds[index] = result
            return result
        }
        // Only a handful of these are ever read, so the matrices are resolved
        // here but decomposed on demand below.
        self.worlds = nodes.indices.map { world(at: $0) }
    }

    package func contains(_ index: Int) -> Bool {
        worlds.indices.contains(index)
    }

    package func parent(at index: Int) -> Int? {
        hierarchy.parent(at: index)
    }

    package func worldMatrix(at index: Int) -> simd_float4x4 {
        contains(index) ? worlds[index] : matrix_identity_float4x4
    }

    package func parentWorldMatrix(at index: Int) -> simd_float4x4 {
        guard let parent = parent(at: index) else { return matrix_identity_float4x4 }
        return worldMatrix(at: parent)
    }

    package func worldRotation(at index: Int) -> simd_quatf {
        contains(index) ? GLTFNodeTransform(matrix: worlds[index]).rotation : quat_identity_float
    }

    package func parentWorldRotation(at index: Int) -> simd_quatf {
        guard let parent = parent(at: index) else { return quat_identity_float }
        return worldRotation(at: parent)
    }

    package func worldPosition(at index: Int) -> SIMD3<Float> {
        contains(index) ? worlds[index].translation : .zero
    }
}
