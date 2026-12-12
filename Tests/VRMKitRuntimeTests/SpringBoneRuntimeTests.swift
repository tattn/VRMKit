import Foundation
import Testing
import SIMDCompat
@testable import VRMKit
@testable import VRMKitRuntime

/// The spring bone simulation the renderer swings its bones with.
@Suite
struct SpringBoneRuntimeTests {
    private static let setting = SpringBoneJointSetting(stiffnessForce: 1,
                                                        gravityPower: 1,
                                                        gravityDir: SIMD3(0, -1, 0),
                                                        dragForce: 0.5,
                                                        hitRadius: 0.02)

    /// A model stating none of the joint fields swings on the defaults
    /// `VRMC_springBone` declares, not on VRM 0.x's.
    @Test
    func testAVRM1JointFallsBackToTheDefaultsItsSpecDeclares() throws {
        let joint = try JSONDecoder().decode(VRM1.SpringBone.Spring.Joint.self,
                                             from: Data(#"{"node": 3}"#.utf8))

        let setting = try SpringBoneJointSetting(vrm1Joint: joint)

        #expect(setting.stiffnessForce == 1.0)
        #expect(setting.gravityPower == 0.0)
        #expect(setting.gravityDir == SIMD3<Float>(0, -1, 0))
        #expect(setting.dragForce == 0.5)
        #expect(setting.hitRadius == 0.0)
    }

    /// UniVRM swings a joint whose values lie outside the ranges `VRMC_springBone` states,
    /// which a model migrated from VRM 0.x carries, so each is read as the nearest value
    /// that swings alike: no stiffness or hit radius, a drag force in 0...1, and a negative
    /// gravity power pulling against the gravity direction.
    @Test
    func testAJointOutsideTheRangesItsSpecStatesIsReadAsTheNearestValue() throws {
        let joint = try JSONDecoder().decode(
            VRM1.SpringBone.Spring.Joint.self,
            from: Data(#"{"node": 3, "stiffness": -1, "gravityPower": -0.5, "dragForce": 1.5, "hitRadius": -0.1}"#.utf8)
        )

        let setting = try SpringBoneJointSetting(vrm1Joint: joint)

        #expect(setting.stiffnessForce == 0)
        #expect(setting.gravityDir * setting.gravityPower == SIMD3<Float>(0, 0.5, 0))
        #expect(setting.dragForce == 1)
        #expect(setting.hitRadius == 0)
    }

    /// A value past what a `Float` holds has no nearest one that swings, and would leave
    /// NaN in every tail measured against it.
    @Test(arguments: [#"{"node": 3, "stiffness": 1e100}"#,
                      #"{"node": 3, "dragForce": -1e100}"#,
                      #"{"node": 3, "hitRadius": -1e100}"#])
    func testAJointOfAValueNoFloatHoldsIsRefused(json: String) throws {
        let joint = try JSONDecoder().decode(VRM1.SpringBone.Spring.Joint.self, from: Data(json.utf8))

        #expect(throws: VRMError.self) { try SpringBoneJointSetting(vrm1Joint: joint) }
    }

    /// A `VRMC_springBone` collider states a sphere or a capsule. One that
    /// states neither still collides, since a joint adds its own hit radius to
    /// the collider's, so it is refused rather than kept at zero radius.
    @Test(arguments: [#"{"node": 0, "shape": {}}"#,
                      #"{"node": 0, "shape": {"sphere": {"offset": [0, 0, 0], "radius": 1},"#
                          + #""capsule": {"offset": [0, 0, 0], "radius": 1, "tail": [0, 1, 0]}}}"#])
    func testAColliderThatIsNeitherASphereNorACapsuleIsRefused(json: String) throws {
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(VRM1.SpringBone.Collider.self, from: Data(json.utf8))
        }
    }

    /// UniVRM swings a collider of a negative radius, in either version.
    @Test
    func testAColliderWithANegativeRadiusIsReadAsNone() throws {
        let json = #"{"node": 0, "shape": {"sphere": {"offset": [0, 0, 0], "radius": -1}}}"#
        let collider = try JSONDecoder().decode(VRM1.SpringBone.Collider.self, from: Data(json.utf8))
        let vrm0Collider = try JSONDecoder().decode(VRM0.SecondaryAnimation.ColliderGroup.Collider.self,
                                                    from: Data(#"{"radius": -1}"#.utf8))

        #expect(try SpringBoneColliderShape(vrm1Collider: collider) == .sphere(offset: .zero, radius: 0))
        #expect(try SpringBoneColliderShape(vrm0Collider: vrm0Collider) == .sphere(offset: .zero, radius: 0))
    }

    /// VRM 0.x states a collider in Unity's space. VRoid puts the head's collider a little
    /// behind the head bone, and taken as written it would sit in front, since the model
    /// faces -Z in node space, pushing the front hair off the forehead.
    @Test
    func testAVRM0ColliderStaysOnTheSideOfTheBoneItIsStatedOn() throws {
        let collider = try JSONDecoder().decode(
            VRM0.SecondaryAnimation.ColliderGroup.Collider.self,
            from: Data(#"{"offset": {"x": 0.01, "y": 0.1, "z": -0.014}, "radius": 0.1}"#.utf8)
        )

        let shape = try SpringBoneColliderShape(vrm0Collider: collider)

        #expect(shape == .sphere(offset: SIMD3(0.01, 0.1, 0.014), radius: 0.1))
    }

    /// VRM 0.x states the gravity direction in Unity's space as well.
    @Test
    func testAVRM0GravityDirectionIsTakenIntoNodeSpace() throws {
        let group = try JSONDecoder().decode(
            VRM0.SecondaryAnimation.BoneGroup.self,
            from: Data(#"{"bones": [0], "gravityDir": {"x": 0.1, "y": -1, "z": 0.5}}"#.utf8)
        )

        let setting = try SpringBoneJointSetting(vrm0BoneGroup: group)

        #expect(setting.gravityDir == SIMD3<Float>(0.1, -1, -0.5))
    }

    /// UniVRM swings a VRM 0.x bone group whose hit radius is negative.
    @Test
    func testAVRM0NegativeHitRadiusIsReadAsNone() throws {
        let group = try JSONDecoder().decode(
            VRM0.SecondaryAnimation.BoneGroup.self,
            from: Data(#"{"bones": [0], "hitRadius": -0.01}"#.utf8)
        )

        let setting = try SpringBoneJointSetting(vrm0BoneGroup: group)

        #expect(setting.hitRadius == 0)
    }

    /// UniVRM pulls a VRM 0.x bone group whose gravity power is negative against its
    /// gravity direction.
    @Test
    func testAVRM0NegativeGravityPowerPullsTheOtherWay() throws {
        let group = try JSONDecoder().decode(
            VRM0.SecondaryAnimation.BoneGroup.self,
            from: Data(#"{"bones": [0], "gravityPower": -0.5, "gravityDir": {"x": 0, "y": -1, "z": 0}}"#.utf8)
        )

        let setting = try SpringBoneJointSetting(vrm0BoneGroup: group)

        #expect(setting.gravityPower == 0.5)
        #expect(setting.gravityDir * setting.gravityPower == SIMD3<Float>(0, 0.5, 0))
    }

    /// The length a joint holds its tail at is the world distance to it, so a
    /// scaled joint swings the bone the length it is drawn at.
    @Test
    func testBoneLengthIsMeasuredInWorldSpace() throws {
        // A joint whose space is scaled by two.
        let joint = try #require(SpringBoneJoint(head: .zero,
                                                 localTail: SIMD3(0, -1, 0),
                                                 worldTail: SIMD3(0, -2, 0),
                                                 initialLocalRotation: .identity,
                                                 center: nil))

        #expect(joint.boneLength == 2)
        #expect(joint.boneAxis == SIMD3<Float>(0, -1, 0))
    }

    /// A pair with no length has no direction to swing in either, and
    /// normalizing one would leave NaN in every frame that follows.
    @Test
    func testAPairWithNoLengthIsNotSimulated() {
        let head = SIMD3<Float>(1, 2, 3)

        #expect(SpringBoneJoint(head: head,
                                localTail: .zero,
                                worldTail: head,
                                initialLocalRotation: .identity,
                                center: nil) == nil)
    }

    /// A tail sitting exactly on a collider has no direction to be pushed out
    /// along, which must not leave the joint rotating by NaN.
    @Test
    func testATailSittingOnAColliderStillRotatesFinitely() throws {
        var joint = try #require(SpringBoneJoint(head: .zero,
                                                 localTail: SIMD3(0, -1, 0),
                                                 worldTail: SIMD3(0, -1, 0),
                                                 initialLocalRotation: .identity,
                                                 center: nil))
        let collider = SpringBoneCollider(head: SIMD3(0, -1, 0), tail: nil, radius: 0.1)

        let rotation = joint.update(deltaTime: 1.0 / 60.0,
                                    setting: Self.setting,
                                    head: .zero,
                                    parentRotation: .identity,
                                    center: nil,
                                    colliders: [collider])

        #expect(simd_length(rotation.vector).isFinite)
    }

    /// `simd_quatf(from:to:)` asks for unit vectors, and the bone the joint
    /// points along is as long as the bone. A rotation carrying that length
    /// scales whatever it is applied to.
    @Test(arguments: [Float(0.07), 1, 12])
    func testTheRotationAJointAnswersWithIsAUnitQuaternion(boneLength: Float) throws {
        var joint = try #require(SpringBoneJoint(head: .zero,
                                                 localTail: SIMD3(0, 0, 1),
                                                 worldTail: SIMD3(0, 0, boneLength),
                                                 initialLocalRotation: .identity,
                                                 center: nil))

        for _ in 0..<30 {
            let rotation = joint.update(deltaTime: 1.0 / 60.0,
                                        setting: Self.setting,
                                        head: .zero,
                                        parentRotation: .identity,
                                        center: nil,
                                        colliders: [])
            #expect(abs(simd_length(rotation) - 1) < 1e-5)
        }
    }

    /// A step part of the way through a frame meets a collider part of the way along its
    /// move, a plane turned part of the way.
    @Test
    func testAColliderPartOfTheWayThroughAFrameIsPartOfTheWayAlongItsMove() {
        let capsule = SpringBoneCollider(head: SIMD3(2, 0, 0), tail: SIMD3(2, 2, 0), radius: 0.1)
        let movedCapsule = SpringBoneCollider(head: .zero, tail: SIMD3(0, 2, 0), radius: 0.1)
        let halfway = capsule.interpolated(from: movedCapsule, progress: 0.25)
        #expect(simd_distance(halfway.head, SIMD3(0.5, 0, 0)) < 1e-6)
        #expect(simd_distance(halfway.tail!, SIMD3(0.5, 2, 0)) < 1e-6)

        let plane = SpringBoneCollider(head: .zero, tail: nil, radius: 0, kind: .plane(normal: SIMD3(1, 0, 0)))
        let turnedPlane = SpringBoneCollider(head: .zero, tail: nil, radius: 0, kind: .plane(normal: SIMD3(0, 1, 0)))
        guard case .plane(let normal) = plane.interpolated(from: turnedPlane, progress: 0.5).kind else {
            Issue.record("a plane stays a plane")
            return
        }
        #expect(simd_distance(normal, simd_normalize(SIMD3(1, 1, 0))) < 1e-6)
    }

    /// A joint is passed over as clear of a collider only where measuring it would have
    /// found it clear, right up to where the two touch, and never for a collider that
    /// keeps joints in or a plane.
    @Test
    func testAJointPassedOverAsClearOfAColliderIsOneMeasuredClear() {
        let hitRadius: Float = 0.02
        let colliders = [SpringBoneCollider(head: SIMD3(0.3, 1.2, -0.1), tail: nil, radius: 0.1),
                         SpringBoneCollider(head: SIMD3(0.3, 1.2, -0.1), tail: SIMD3(0.5, 1.6, 0.2), radius: 0.07),
                         SpringBoneCollider(head: .zero, tail: nil, radius: 0)]
        for collider in colliders {
            let reach = collider.radius + hitRadius
            // Across the surface the joint touches at, a millionth of the reach at a time.
            for step in -2000...2000 {
                let point = collider.head + simd_normalize(SIMD3<Float>(-1, -0.4, 0.3)) * reach * (1 + Float(step) * 1e-6)
                if collider.isClear(of: point, hitRadius: hitRadius) {
                    #expect(collider.separation(of: point, hitRadius: hitRadius).distance > 0)
                }
            }
            #expect(collider.isClear(of: collider.head + SIMD3(0, -1, 0), hitRadius: hitRadius))
        }

        let inside = SpringBoneCollider(head: .zero, tail: nil, radius: 0.1, kind: .inside)
        let plane = SpringBoneCollider(head: .zero, tail: nil, radius: 0, kind: .plane(normal: SIMD3(0, 1, 0)))
        #expect(!inside.isClear(of: SIMD3(0, 5, 0), hitRadius: hitRadius))
        #expect(!plane.isClear(of: SIMD3(0, 5, 0), hitRadius: hitRadius))
    }
}
