import Foundation
import SIMDCompat
import Testing
import VRMKit
import VRMTestSupport
@testable import VRMKitRuntime

/// What a scene draws, read with no renderer: the nodes, the skins parents first, one mesh
/// per way a node draws a glTF mesh, its slots each naming their material, the materials as
/// read and the images as stored.
@Suite
struct GLTFAssetTests {
    @Test(arguments: VRMSampleAsset.allCases)
    func testEveryMeshAVRMDrawsIsReadWithItsSlotsMaterials(asset: VRMSampleAsset) async throws {
        let vrm = try VRM(data: asset.data)
        let read = try await GLTFAsset.load(vrm: vrm)

        #expect(read.nodes.count == vrm.document.gltf.nodes.count)
        #expect(!read.meshes.isEmpty)
        for mesh in read.meshes {
            #expect(mesh.materialIndices.count == mesh.geometry.slots.count)
            #expect(mesh.geometry.vertexCount > 0)
        }
        for (node, index) in read.meshIndicesByNode {
            #expect(read.nodes[node].mesh == read.meshes[index].meshIndex)
        }
    }

    /// A joint never comes before the joint it hangs off, so a pose can be solved in order.
    @Test(arguments: VRMSampleAsset.allCases)
    func testSkinJointsFollowTheirParents(asset: VRMSampleAsset) async throws {
        let read = try await GLTFAsset.load(vrm: try VRM(data: asset.data))
        #expect(!read.skins.isEmpty)
        for skin in read.skins {
            #expect(skin.joints.count == skin.parents.count)
            #expect(skin.joints.count == skin.inverseBindMatrices.count)
            for (joint, parent) in skin.parents.enumerated() {
                guard let parent else { continue }
                #expect(parent < joint)
                #expect(ancestors(of: skin.joints[joint], in: read).contains(skin.joints[parent]))
            }
        }
    }

    /// VRM's first-person settings cut the head out of the meshes a first-person camera draws.
    @Test
    func testAVRMMeshDrawnWithTheHeadCutCarriesTheFirstPersonTriangles() async throws {
        let read = try await GLTFAsset.load(vrm: try VRM(data: VRMSampleAsset.aliciaSolid.data))
        let cut = read.meshes.filter(\.cutsHead)
        #expect(!cut.isEmpty)
        #expect(cut.contains { $0.geometry.slots.contains { $0.firstPersonIndexRange != nil } })
    }

    /// A renderer that never draws from the model's own eyes leaves the cut out, and draws
    /// the same triangles in third person.
    @Test
    func testAVRMLoadedWithoutTheFirstPersonCarriesNoCut() async throws {
        let vrm = try VRM(data: VRMSampleAsset.aliciaSolid.data)
        let prepared = try await GLTFAsset.load(vrm: vrm)
        let unprepared = try await GLTFAsset.load(vrm: vrm, preparesFirstPerson: false)

        #expect(!unprepared.meshes.contains { $0.cutsHead })
        #expect(!unprepared.meshes.contains { $0.geometry.slots.contains { $0.firstPersonIndexRange != nil } })
        #expect(unprepared.meshes.map(\.geometry.indices.count).reduce(0, +)
            < prepared.meshes.map(\.geometry.indices.count).reduce(0, +))
        for (node, index) in unprepared.meshIndicesByNode {
            let preparedMesh = try #require(prepared.mesh(drawnByNode: node))
            #expect(thirdPersonTriangles(of: unprepared.meshes[index]) == thirdPersonTriangles(of: preparedMesh))
        }
    }

    private func thirdPersonTriangles(of mesh: GLTFAsset.Mesh) -> [UInt32] {
        mesh.geometry.slots.indices.flatMap { mesh.geometry.triangleIndices(ofSlot: $0) }
    }

    @Test
    func testAPlainGLTFReadsItsSkinAndMorphTargets() async throws {
        let skinned = try await GLTFAsset.load(document: try GLTFDocument(withURL: GLTFSampleAsset.simpleSkin.url))
        let skinnedMesh = try #require(skinned.meshes.first)
        #expect(skinnedMesh.skinIndex == 0)
        #expect(skinnedMesh.geometry.isSkinned)
        #expect(skinnedMesh.materialIndices == [nil])

        let morphed = try await GLTFAsset.load(document: try GLTFDocument(withURL: GLTFSampleAsset.simpleMorph.url))
        let morphedMesh = try #require(morphed.meshes.first)
        #expect(morphedMesh.geometry.blendShapeTargetCount == 2)
        let node = try #require(morphed.meshIndicesByNode.keys.first)
        #expect(morphed.nodes[node].initialMorphWeights == [0.5, 0.5])
    }

    // MARK: - Materials and images

    /// A VRM 1.0 model's materials read as MToon, and the textures they sample name images of the asset.
    @Test
    func testAVRM1ModelsMaterialsReadAsMToon() async throws {
        let read = try await GLTFAsset.load(vrm: try VRM(data: VRMSampleAsset.seedSan.data))
        #expect(read.materials.count == read.document.gltf.materials.count)
        let mtoon = read.materials.compactMap { material -> MToonMaterialDescriptor? in
            guard case .mtoon(let descriptor) = material.shading else { return nil }
            return descriptor
        }
        #expect(!mtoon.isEmpty)
        let base = try #require(mtoon.compactMap(\.baseColorTexture).first)
        #expect(read.images.indices.contains(try read.imageIndex(ofTexture: base.index)))
        for material in read.materials {
            #expect((material.renderQueue != nil) == (material.alphaMode == .BLEND))
        }
    }

    /// VRM 0.x shader metadata decides how a material draws: an unlit shader reads flat, and
    /// a transparent one blends in the queue the model recorded.
    @Test
    func testAVRM0ModelsUnlitShadersReadFlatInTheirRecordedQueue() async throws {
        let vrm = try VRM(data: VRMSampleAsset.aliciaSolid.data)
        let read = try await GLTFAsset.load(vrm: vrm)
        for material in read.materials {
            guard case .unlit = material.shading else {
                Issue.record("material \(material.index) reads as \(material.shading)")
                continue
            }
            let property = try #require(vrm.vrm0MaterialProperty(at: material.index))
            #expect(material.renderQueue == (material.alphaMode == .BLEND ? property.renderQueue : nil))
        }
        #expect(read.materials.contains { $0.alphaMode == .BLEND })
    }

    @Test
    func testAPlainGLTFsImageIsReadAsStored() async throws {
        let read = try await GLTFAsset.load(document: try GLTFDocument(withURL: GLTFSampleAsset.simpleTexture.url))
        let material = try #require(read.materials.first)
        guard case .physicallyBased = material.shading else {
            Issue.record("a metallic-roughness material reads as \(material.shading)")
            return
        }
        let image = try #require(read.images.first)
        #expect(try image.data().starts(with: [0x89, 0x50, 0x4E, 0x47]))
        #expect(try read.sampler(ofTexture: 0) != nil)
    }

    /// A texture reads the WebP image `EXT_texture_webp` names over its core `source`, and a
    /// document requiring the extension reads.
    @Test(arguments: [true, false])
    func testATextureReadsTheWebPImageItsExtensionNames(keepsFallback: Bool) async throws {
        var webp = 0
        let data = try VRMSampleAsset.seedSan.rewritingJSON { json in
            webp = WebPFixture.pointTextures(of: &json, keepsFallback: keepsFallback)
        }
        let read = try await GLTFAsset.load(vrm: try VRM(data: data))
        #expect(try read.imageIndex(ofTexture: 0) == webp)
        #expect(try read.images[webp].data().starts(with: Array("RIFF".utf8)))
    }

    /// `KHR_texture_transform` is read once per material, off its first UV-accessed texture.
    @Test
    func testAMaterialReadsThroughItsFirstTexturesTransform() async throws {
        let read = try await GLTFAsset.load(document: try GLTFDocument(withURL: GLTFSampleAsset.textureTransformTest.url))
        #expect(read.materials[0].uvTransform.offset == SIMD2(0.5, 0))
        #expect(read.materials[1].uvTransform.offset == SIMD2(0, 0.5))
        #expect(abs(read.materials[3].uvTransform.rotation - 0.39269908) < 1e-6)
    }

#if canImport(CoreGraphics)
    /// A MASK material whose sampled base color never falls below the cutoff reads as drawn
    /// opaque; one cutting anything out stays MASK. Seed-san's hair texture carries no alpha.
    @Test(arguments: [(Float(1), GLTF.Material.AlphaMode.OPAQUE), (0.2, .MASK)])
    func testAMaskMaterialDiscardingNothingReadsAsDrawnOpaque(baseColorAlpha: Float,
                                                              resolved: GLTF.Material.AlphaMode) async throws {
        let data = try VRMSampleAsset.seedSan.rewritingJSON { json in
            var materials = json.objects("materials")
            materials[0]["alphaMode"] = .string("MASK")
            var pbr = materials[0].object("pbrMetallicRoughness") ?? [:]
            pbr["baseColorFactor"] = .simd(SIMD4<Float>(1, 1, 1, baseColorAlpha))
            materials[0]["pbrMetallicRoughness"] = .object(pbr)
            json["materials"] = .objects(materials)
        }
        let read = try await GLTFAsset.load(vrm: try VRM(data: data))
        #expect(read.materials[0].alphaMode == .MASK)
        #expect(read.materials[0].resolvedAlphaMode == resolved)
        let undecided = try await GLTFAsset.load(vrm: try VRM(data: data), cutoutCoverage: .none)
        #expect(undecided.materials[0].resolvedAlphaMode == .MASK)

        let requests = MaskRequests()
        let fromMasks = try await GLTFAsset.load(vrm: try VRM(data: data), cutoutCoverage: .masks { request in
            await requests.append(request)
            return try request.decodingImage()
        })
        #expect(fromMasks.materials[0].resolvedAlphaMode == resolved)
        // A factor under the cutoff cuts the material out whatever its image holds.
        let asked = await requests.all
        #expect(asked.count == (baseColorAlpha < 0.5 ? 0 : 1))
        if let request = asked.first {
            #expect(request.alphaThreshold == Int((0.5 / baseColorAlpha * 255).rounded(.up)))
            #expect(try request.image.data() == fromMasks.images[request.image.index].data())
        }
    }

    /// A base color image that cannot be decoded tells nothing of its alpha, so the material
    /// stays MASK, and the read does not fail over it.
    @Test
    func testAMaskMaterialWithAnUnreadableImageStaysMask() async throws {
        let data = try VRMSampleAsset.seedSan.rewritingJSON { json in
            var materials = json.objects("materials")
            materials[0]["alphaMode"] = .string("MASK")
            json["materials"] = .objects(materials)
            let texture = try #require(materials[0].object("pbrMetallicRoughness")?.object("baseColorTexture")?["index"]?.intValue)
            let image = try #require(json.objects("textures")[texture]["source"]?.intValue)
            var images = json.objects("images")
            images[image] = ["uri": .string("data:image/png;base64,AAAA"), "mimeType": .string("image/png")]
            json["images"] = .objects(images)
        }
        let read = try await GLTFAsset.load(vrm: try VRM(data: data))
        #expect(read.materials[0].resolvedAlphaMode == .MASK)
    }
#endif

    /// A mask source decides without decoding: a mask cutting nothing out draws the material
    /// opaque, one cutting every texel out or one it cannot give leaves it MASK.
    @Test(arguments: [(Optional([UInt8]()), GLTF.Material.AlphaMode.OPAQUE),
                      ([UInt8](repeating: 0xFF, count: 256 * 256 / 8), .MASK),
                      (nil, .MASK)])
    func testAMaskSourceDecidesWhichMaskMaterialsDrawOpaque(bits: [UInt8]?,
                                                           resolved: GLTF.Material.AlphaMode) async throws {
        let data = try VRMSampleAsset.seedSan.rewritingJSON { json in
            var materials = json.objects("materials")
            materials[0]["alphaMode"] = .string("MASK")
            json["materials"] = .objects(materials)
        }
        let read = try await GLTFAsset.load(vrm: try VRM(data: data), cutoutCoverage: .masks { _ in
            guard let bits, let mask = GLTFCutoutMask(width: 256, height: 256, bits: bits) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return mask
        })
        #expect(read.materials[0].resolvedAlphaMode == resolved)
    }

    /// A document requiring what the read cannot honor fails it, rather than reading as if
    /// the extension were absent.
    @Test
    func testARequiredExtensionThisDoesNotReadFailsTheRead() async throws {
        func requiring(_ name: String, springBoneSpecVersion: String = "1.0") throws -> Data {
            try VRMSampleAsset.seedSan.rewritingJSON { json in
                json["extensionsRequired"] = .strings([name])
                var extensions = json.object("extensions") ?? [:]
                var springBone = extensions.object("VRMC_springBone") ?? [:]
                springBone.set("specVersion", springBoneSpecVersion)
                extensions.set("VRMC_springBone", springBone)
                json.set("extensions", extensions)
            }
        }

        _ = try await GLTFAsset.load(vrm: try VRM(data: requiring("VRMC_springBone")))
        _ = try await GLTFAsset.load(document: try VRM(data: requiring("VRMC_materials_mtoon")).document)
        await #expect(throws: VRMError.self) {
            try await GLTFAsset.load(vrm: try VRM(data: requiring("FAKE_required_extension")))
        }
        await #expect(throws: VRMError.self) {
            try await GLTFAsset.load(document: try VRM(data: requiring("FAKE_required_extension")).document)
        }
        await #expect(throws: VRMError.self) {
            try await GLTFAsset.load(vrm: try VRM(data: requiring("VRMC_springBone", springBoneSpecVersion: "999.0")))
        }
    }

    /// A MToon material of a spec version this does not read would draw as Unlit, which a
    /// document requiring MToon rules out; without the requirement it reads as Unlit.
    @Test(arguments: [true, false])
    func testAnUnreadableMToonVersionFailsTheReadOnlyWhenRequired(required: Bool) async throws {
        let data = try VRMSampleAsset.seedSan.rewritingJSON { json in
            if required {
                json["extensionsRequired"] = .strings(["VRMC_materials_mtoon"])
            }
            var materials = json.objects("materials")
            let index = try #require(materials.firstIndex { $0.object("extensions")?.object("VRMC_materials_mtoon") != nil })
            var extensions = materials[index].object("extensions") ?? [:]
            var mtoon = extensions.object("VRMC_materials_mtoon") ?? [:]
            mtoon.set("specVersion", "999.0")
            extensions.set("VRMC_materials_mtoon", mtoon)
            materials[index].set("extensions", extensions)
            json["materials"] = .objects(materials)
        }
        if required {
            await #expect(throws: VRMError.self) {
                try await GLTFAsset.load(vrm: try VRM(data: data))
            }
        } else {
            _ = try await GLTFAsset.load(vrm: try VRM(data: data))
        }
    }

    private func ancestors(of node: Int, in asset: GLTFAsset) -> [Int] {
        var ancestors: [Int] = []
        var current = asset.nodes[node].parent
        while let parent = current {
            ancestors.append(parent)
            current = asset.nodes[parent].parent
        }
        return ancestors
    }
}

private actor MaskRequests {
    private(set) var all: [GLTFCutoutMaskRequest] = []

    func append(_ request: GLTFCutoutMaskRequest) {
        all.append(request)
    }
}
