import SIMDCompat

/// One primitive decoded, with what a mesh derives from it vertex by vertex: the
/// first-person mask and the skin influences.
package struct GLTFPreparedPrimitive: @unchecked Sendable {
    package let geometry: GLTFPrimitiveGeometry
    /// Whether ``firstPersonMask`` was cut for a node with head joints.
    package let cutsHead: Bool
    package let firstPersonMask: FirstPersonPrimitiveMask
    /// Nil for an unskinned primitive.
    package let jointInfluences: GLTFJointInfluences?
    /// The vertices where the model rests them, which for a skinned primitive is where its
    /// joints at rest carry them.
    package let bounds: GLTFBounds

    package init(geometry: GLTFPrimitiveGeometry,
                 cutsHead: Bool,
                 firstPersonMask: FirstPersonPrimitiveMask,
                 jointInfluences: GLTFJointInfluences?,
                 bounds: GLTFBounds) {
        self.geometry = geometry
        self.cutsHead = cutsHead
        self.firstPersonMask = firstPersonMask
        self.jointInfluences = jointInfluences
        self.bounds = bounds
    }
}

/// A skinned primitive's influences: four joints per vertex in the skin's joint order,
/// with the weights renormalized to sum to one.
package struct GLTFJointInfluences: Sendable {
    package let joints: [SIMD4<UInt32>]
    package let weights: [SIMD4<Float>]

    package init(joints: [SIMD4<UInt32>], weights: [SIMD4<Float>]) {
        self.joints = joints
        self.weights = weights
    }
}
