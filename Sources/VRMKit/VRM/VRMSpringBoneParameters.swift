import SIMDCompat

/// The ranges a spring bone parameter is read and written in, so adding a spring and
/// simulating one agree. VRM 0.x states none, so its runtime's ranges are used.
package enum VRMSpringBoneParameters {
    /// The nearest value not negative, for reading a model UniVRM swings although it states
    /// a negative one. One that is not finite is left as it is for the checks to refuse.
    package static func nearestNonnegative(_ value: Float) -> Float {
        value.isFinite ? max(value, 0) : value
    }

    /// The nearest drag force in 0...1, as ``nearestNonnegative(_:)`` reads.
    package static func nearestDragForce(_ dragForce: Float) -> Float {
        dragForce.isFinite ? min(max(dragForce, 0), 1) : dragForce
    }

    /// NaN spreads from one tail to every position it is measured against, and a
    /// negative stiffness or radius pulls the wrong way.
    package static func requireFiniteNonnegative(_ value: Float,
                                                 named name: String,
                                                 kind: VRMError.Kind = .dataInconsistent) throws {
        guard value.isFinite, value >= 0 else {
            throw VRMError(kind: kind, message: "spring bone \(name) must be finite and nonnegative, not \(value)")
        }
    }

    /// A drag force outside 0...1 grows last frame's move instead of damping it.
    package static func requireDragForce(_ dragForce: Float,
                                         kind: VRMError.Kind = .dataInconsistent) throws {
        guard dragForce.isFinite, (0...1).contains(dragForce) else {
            throw VRMError(kind: kind, message: "spring bone drag force must be finite and in 0...1")
        }
    }

    package static func requireFinite(_ vector: SIMD3<Float>,
                                      named name: String,
                                      kind: VRMError.Kind = .dataInconsistent) throws {
        guard vector.x.isFinite, vector.y.isFinite, vector.z.isFinite else {
            throw VRMError(kind: kind, message: "spring bone \(name) cannot contain infinity or NaN")
        }
    }
}
