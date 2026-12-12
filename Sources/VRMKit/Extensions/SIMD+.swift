import SIMDCompat

package extension SIMD3 where Scalar == Float {
    init(_ values: [Double]?, `default` defaultValue: SIMD3<Float>) {
        self.init(Float(values?[safe: 0] ?? Double(defaultValue.x)),
                  Float(values?[safe: 1] ?? Double(defaultValue.y)),
                  Float(values?[safe: 2] ?? Double(defaultValue.z)))
    }

    var normalized: SIMD3 {
        simd_normalize(self)
    }

    var length_squared: Scalar {
        simd_length_squared(self)
    }
}

package extension SIMD4 where Scalar == Float {
    init(_ values: [Double]?, `default` defaultValue: SIMD4<Float>) {
        guard let values else {
            self = defaultValue
            return
        }
        self.init(Float(values[safe: 0] ?? Double(defaultValue.x)),
                  Float(values[safe: 1] ?? Double(defaultValue.y)),
                  Float(values[safe: 2] ?? Double(defaultValue.z)),
                  Float(values[safe: 3] ?? Double(defaultValue.w)))
    }
}

package extension SIMD2 where Scalar == Float {
    init(_ values: [Double]?, `default` defaultValue: Float) {
        self.init(Float(values?[safe: 0] ?? Double(defaultValue)),
                  Float(values?[safe: 1] ?? Double(defaultValue)))
    }
}

package extension simd_quatf {
    /// The unit quaternion with the same orientation, or identity when the
    /// vector holds none, since writing glTF needs unit quaternions.
    ///
    /// Dividing by the largest component first keeps the orientation of one far
    /// from unit length, which squaring would lose to underflow or overflow.
    var safelyNormalized: simd_quatf {
        guard vector.x.isFinite, vector.y.isFinite,
              vector.z.isFinite, vector.w.isFinite else { return quat_identity_float }
        // Lane by lane: the standard library's `max()` is a loop over the lanes that is not
        // inlined, which costs more than the rest of this on every node matrix composed.
        let magnitude = simd_abs(vector)
        let largest = max(max(magnitude.x, magnitude.y), max(magnitude.z, magnitude.w))
        guard largest > 0 else { return quat_identity_float }
        return simd_quatf(vector: simd_normalize(vector / largest))
    }

    static func * (_ left: simd_quatf, _ right: SIMD3<Float>) -> SIMD3<Float> {
        simd_act(left, right)
    }
}

package let quat_identity_float = simd_quatf(matrix_identity_float4x4)

package extension simd_float4x4 {
    var translation: SIMD3<Float> {
        SIMD3<Float>(columns.3.x, columns.3.y, columns.3.z)
    }

    func multiplyPoint(_ v: SIMD3<Float>) -> SIMD3<Float> {
        let result = simd_mul(self, SIMD4<Float>(v.x, v.y, v.z, 1))
        // An affine transform leaves w at exactly 1, where dividing changes nothing.
        guard result.w != 0, result.w != 1 else {
            return SIMD3<Float>(result.x, result.y, result.z)
        }
        return SIMD3<Float>(result.x / result.w, result.y / result.w, result.z / result.w)
    }
}
