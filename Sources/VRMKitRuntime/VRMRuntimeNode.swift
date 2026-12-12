import SIMDCompat
import VRMKit

/// A scene graph node the VRM runtimes pose, and the whole of what a renderer
/// has to provide. The runtimes compose world transforms from local ones where they
/// can, so a long spring costs local reads rather than walks up to the root.
package protocol VRMRuntimeNode: AnyObject {
    /// This same type. A renderer's node type is not final, and a protocol a
    /// non-final class conforms to cannot name `Self` in a stored position.
    associatedtype RuntimeNode: VRMRuntimeNode where RuntimeNode.RuntimeNode == RuntimeNode

    var runtimeParent: RuntimeNode? { get }
    var runtimeChildren: [RuntimeNode] { get }

    var localMatrix: simd_float4x4 { get }
    /// The translation ``localMatrix`` carries.
    var localTranslation: SIMD3<Float> { get }
    var localRotation: simd_quatf { get }

    /// Writes the rotation back, leaving the translation and the scale alone.
    func setLocalRotation(_ rotation: simd_quatf)

    var worldMatrix: simd_float4x4 { get }
    var worldRotation: simd_quatf { get }
}

extension VRMRuntimeNode {
    /// Writes `rotation` back unless the node already holds it, and answers whether it
    /// moved: a renderer re-solves its skin pose only for the nodes that did. A
    /// quaternion and its negation are the same rotation, so neither counts as a move.
    /// `tolerance` is the largest difference in a component that still counts as held.
    func setLocalRotationIfMoved(_ rotation: simd_quatf, tolerance: Float = 0) -> Bool {
        guard !localRotation.isSameRotation(as: rotation, tolerance: tolerance) else { return false }
        setLocalRotation(rotation)
        return true
    }

    var worldTransform: SpringBoneWorldTransform {
        SpringBoneWorldTransform(matrix: worldMatrix, rotation: worldRotation)
    }

    var worldPosition: SIMD3<Float> { worldMatrix.translation }

    /// This node's world transform under an already solved parent one, so a rig walks a
    /// chain without asking the renderer where each node ended up.
    func worldTransform(under parent: SpringBoneWorldTransform) -> SpringBoneWorldTransform {
        SpringBoneWorldTransform(matrix: parent.matrix * localMatrix,
                                 rotation: parent.rotation * localRotation)
    }

    /// Where ``worldTransform(under:)`` puts this node, which its own rotation and scale do
    /// not move, without composing the matrix.
    func worldPosition(under parent: SpringBoneWorldTransform) -> SIMD3<Float> {
        let position = simd_mul(parent.matrix, SIMD4(localTranslation, 1))
        return SIMD3(position.x, position.y, position.z)
    }
}

extension simd_quatf {
    /// Whether no component differs from `other` by more than `tolerance`. A quaternion
    /// and its negation are the same rotation.
    func isSameRotation(as other: simd_quatf, tolerance: Float) -> Bool {
        Self.isWithin(tolerance, vector - other.vector) || Self.isWithin(tolerance, vector + other.vector)
    }

    /// Lane by lane rather than through `simd_reduce_max`: where Apple's `simd` is not
    /// available that is the standard library's `max()`, a loop over the lanes that is not
    /// inlined and costs several times the comparison.
    private static func isWithin(_ tolerance: Float, _ difference: SIMD4<Float>) -> Bool {
        abs(difference.x) <= tolerance && abs(difference.y) <= tolerance
            && abs(difference.z) <= tolerance && abs(difference.w) <= tolerance
    }
}
