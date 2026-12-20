import Foundation
import Testing
import VRMKit
import VRMTestSupport

@Suite
struct VRM0Tests {

    /// Swift Testing builds the suite once per test, and every test reads the same model.
    private static let model = Result { try VRM0(data: VRMSampleAsset.aliciaSolid.data) }

    let vrm: VRM0

    init() throws {
        vrm = try Self.model.get()
    }

    @Test
    func testMeta() {
        #expect(vrm.meta.title == "Alicia Solid")
        #expect(vrm.meta.author == "DWANGO Co., Ltd.")
        #expect(vrm.meta.contactInformation == "http://3d.nicovideo.jp/alicia/")
        #expect(vrm.meta.reference == "")
        #expect(vrm.meta.texture == 6)
        #expect(vrm.meta.version == "1.0.0")

        #expect(vrm.meta.allowedUserName == "Everyone")
        #expect(vrm.meta.violentUsage == "Disallow")
        #expect(vrm.meta.sexualUsage == "Disallow")
        #expect(vrm.meta.commercialUsage == "Allow")
        #expect(vrm.meta.otherPermissionUrl == "http://3d.nicovideo.jp/alicia/rule.html")

        #expect(vrm.meta.licenseName == "Other")
        #expect(vrm.meta.otherLicenseUrl == "http://3d.nicovideo.jp/alicia/rule.html")
    }

    @Test
    func testMaterialProperties() {
        let target = vrm.materialProperties[3]
        #expect(target.name == "Alicia_face")
        #expect(target.shader == "VRM/UnlitTexture")
        #expect(target.renderQueue == 2000)
        #expect(target.floatProperties.isEmpty)
        #expect(target.keywordMap == ["_ALPHAPREMULTIPLY_ON": true])
        #expect(target.tagMap == ["RenderType": "Opaque"])
        #expect(target.textureProperties == ["_MainTex": 3])
        #expect(target.vectorProperties.isEmpty)
    }

    @Test
    func testHumanoid() {
        #expect(vrm.humanoid.armStretch == 0.05)
        #expect(vrm.humanoid.feetSpacing == 0)
        #expect(vrm.humanoid.hasTranslationDoF == false)
        #expect(vrm.humanoid.legStretch == 0.05)
        #expect(vrm.humanoid.lowerArmTwist == 0.5)
        #expect(vrm.humanoid.lowerLegTwist == 0.5)
        #expect(vrm.humanoid.upperArmTwist == 0.5)
        #expect(vrm.humanoid.upperLegTwist == 0.5)
        #expect(vrm.humanoid.humanBones[0].bone == "hips")
        #expect(vrm.humanoid.humanBones[0].node == 3)
        #expect(vrm.humanoid.humanBones[0].useDefaultValues == true)
    }

    @Test
    func testBlendShapeMaster() {
        let target = vrm.blendShapeMaster.blendShapeGroups[1]
        #expect(target.binds[0].index == 0)
        #expect(target.binds[0].mesh == 3)
        #expect(target.binds[0].weight == 100)
        #expect(target.materialValues.isEmpty)
        #expect(target.name == "A")
        #expect(target.presetName == "a")
        #expect(target.isBinary == false)
    }

    @Test
    func testFirstPerson() {
        #expect(vrm.firstPerson?.firstPersonBone == 36)
        #expect(vrm.firstPerson?.firstPersonBoneOffset.x == 0)
        #expect(vrm.firstPerson?.firstPersonBoneOffset.y == 0.06)
        #expect(vrm.firstPerson?.firstPersonBoneOffset.z == 0)
        #expect(vrm.firstPerson?.meshAnnotations[0].firstPersonFlag == "Auto")
        #expect(vrm.firstPerson?.meshAnnotations[0].mesh == 0)
    }

    /// UniVRM writes a material value without its material name once the material is gone,
    /// which changes nothing, and the rest of the expression still loads.
    @Test
    func testBlendShapeGroupSkipsAMaterialValueWithoutAMaterial() throws {
        let data = try VRMSampleAsset.aliciaSolid.rewritingJSON { json in
            json.withObject("extensions") { extensions in
                extensions.withObject("VRM") { vrm in
                    vrm.withObject("blendShapeMaster") { master in
                        master.updateObject(at: 1, in: "blendShapeGroups") {
                            $0["materialValues"] = .objects([
                                ["propertyName": .string("_Color"), "targetValue": .numbers([1, 0, 0, 1])],
                                ["materialName": .string("Alicia_face"), "propertyName": .string("_Color"),
                                 "targetValue": .numbers([0, 1, 0, 1])],
                            ])
                        }
                    }
                }
            }
        }
        let group = try VRM0(data: data).blendShapeMaster.blendShapeGroups[1]
        #expect(group.materialValues.map(\.materialName) == ["Alicia_face"])
        #expect(group.materialValues.first?.targetValue == [0, 1, 0, 1])
        #expect(group.binds.count == vrm.blendShapeMaster.blendShapeGroups[1].binds.count)
    }

    /// UniVRM leaves out the node of a bone it could not find, as UniVRM-0.93.0 wrote,
    /// or writes -1, and skips that bone rather than refusing the model.
    @Test
    func testHumanoidSkipsABoneWithoutANode() throws {
        let humanoid = try JSONValue(parsing: Data("""
            {"humanBones": [{"bone": "hips", "node": 1, "useDefaultValues": true},
                            {"bone": "leftEye", "useDefaultValues": true},
                            {"bone": "rightEye", "node": -1, "useDefaultValues": true},
                            {"bone": "head", "node": 3, "useDefaultValues": false}]}
            """.utf8)).decode(VRM0.Humanoid.self)

        #expect(humanoid.humanBones.map(\.bone) == ["hips", "head"])
        #expect(humanoid.boneNodes == [.hips: 1, .head: 3])
        #expect(humanoid.humanBones.map(\.useDefaultValues) == [true, false])
    }

    /// Some exporters key the bones by name, the way VRM 1.0 writes them, and those
    /// read as the bones the array would have listed.
    @Test
    func testHumanoidReadsBonesKeyedByName() throws {
        let humanoid = try JSONValue(parsing: Data("""
            {"humanBones": {"hips": {"node": 1}, "leftThumbProximal": {"node": 5}, "neck": {}}}
            """.utf8)).decode(VRM0.Humanoid.self)

        #expect(humanoid.boneNodes == [.hips: 1, .leftThumbMetacarpal: 5])
        #expect(humanoid.humanBones.map(\.useDefaultValues) == [true, true])
    }

    /// A thumbnail texture that is no index is left out, and the rest of the meta still loads.
    @Test
    func testMetaLeavesOutATextureThatIsNoIndex() throws {
        let data = try VRMSampleAsset.aliciaSolid.rewritingJSON { json in
            json.withObject("extensions") { extensions in
                extensions.withObject("VRM") { vrm in
                    vrm.withObject("meta") { $0["texture"] = .string("thumbnail") }
                }
            }
        }
        let loaded = try VRM0(data: data)
        #expect(loaded.meta.texture == nil)
        #expect(loaded.meta.title == vrm.meta.title)
        #expect(loaded.meta.violentUsage == vrm.meta.violentUsage)
    }

    /// Tools write a version that is a number, which reads as the model not stating one,
    /// while the rest still loads.
    @Test
    func testMetaReadsAValueItCannotReadAsUnstated() throws {
        let meta = try JSONValue(parsing: Data("""
            {"title": "avatar", "version": 1.0, "author": ["someone"], "allowedUserName": "Everyone",
             "licenseName": "CC0"}
            """.utf8)).decode(VRM0.Meta.self)

        #expect(meta.title == "avatar")
        #expect(meta.version == nil)
        #expect(meta.author == nil)
        #expect(meta.allowedUserName == "Everyone")
        #expect(meta.licenseName == "CC0")
    }

    /// An annotation without its mesh annotates nothing, and the rest still load.
    @Test
    func testFirstPersonSkipsAnAnnotationWithoutAMesh() throws {
        let data = try VRMSampleAsset.aliciaSolid.rewritingJSON { json in
            json.withObject("extensions") { extensions in
                extensions.withObject("VRM") { vrm in
                    vrm.withObject("firstPerson") { firstPerson in
                        firstPerson["meshAnnotations"] = .objects(
                            firstPerson.objects("meshAnnotations") + [["firstPersonFlag": .string("Both")]]
                        )
                    }
                }
            }
        }
        let loaded = try VRM0(data: data)
        #expect(loaded.firstPerson?.meshAnnotations.count == vrm.firstPerson?.meshAnnotations.count)
    }

    /// An offset written as an array, as VRM 1.0 does, is read the same as one written as an object.
    @Test
    func testFirstPersonOffsetWrittenAsAnArray() throws {
        let firstPerson = try JSONDecoder().decode(
            VRM0.FirstPerson.self,
            from: Data(#"{"firstPersonBone": 36, "firstPersonBoneOffset": [0, 0.06, 0]}"#.utf8)
        )
        #expect(firstPerson.firstPersonBoneOffset == SIMD3<Float>(0, 0.06, 0))
    }

    /// The four curves the gaze passes through, which VRM 1.0 states as range maps.
    @Test
    func testFirstPersonLookAtCurves() throws {
        #expect(vrm.firstPerson?.lookAtTypeName == .bone)
        let inner = try #require(vrm.firstPerson?.lookAtHorizontalInner)
        #expect(inner.xRange == 30)
        #expect(inner.yRange == 10)
        #expect(inner.curve == [0, 0, 0, 1, 1, 1, 1, 0])
        #expect(vrm.firstPerson?.lookAtHorizontalOuter?.yRange == 10)
        #expect(vrm.firstPerson?.lookAtVerticalDown?.yRange == 10)
        // The one map this model tunes away from the rest.
        #expect(vrm.firstPerson?.lookAtVerticalUp?.yRange == 8)
    }

    @Test
    func testSecondaryAnimationBoneGroups() {
        let target = vrm.secondaryAnimation.boneGroups[0]
        #expect(target.bones == [41, 49, 57, 59, 61])
        #expect(target.center == -1)
        #expect(target.colliderGroups == [2, 1, 0, 3, 5, 4, 6])
        #expect(target.comment == "")
        #expect(target.dragForce == 0.4)
        #expect(target.gravityDir.x == 0.0)
        #expect(target.gravityDir.y == -1.0)
        #expect(target.gravityDir.z == 0.0)
        #expect(target.gravityPower == 0.0)
        #expect(target.hitRadius == 0.01)
        #expect(target.stiffness == 0.65)
    }

    @Test
    func testSecondaryAnimationColliderGroups() {
        let target = vrm.secondaryAnimation.colliderGroups[0]
        #expect(target.node == 34)
        #expect(target.colliders[0].offset.x == 0.0)
        #expect(target.colliders[0].offset.y == 0.05)
        #expect(target.colliders[0].offset.z == 0.0)
        #expect(target.colliders[0].radius == 0.09)
    }
}
