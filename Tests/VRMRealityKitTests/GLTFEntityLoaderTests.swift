#if canImport(RealityKit)
import CoreGraphics
import Foundation
import RealityKit
import Testing
import VRMKit
@testable import VRMKitRuntime
import VRMTestSupport
@testable import VRMRealityKit

/// Loads the VRM fixtures through the generic glTF loader: a VRM file is a GLB with
/// extensions, so it doubles as a plain glTF fixture.
@Suite
@MainActor
struct GLTFEntityLoaderTests {
    /// Authoring names the scene it makes as the document's default, which is the one
    /// `loadEntity()` asks a glTF for.
    @Test
    func testAnAuthoredDocumentLoadsThroughItsDefaultScene() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        var document = GLTFEditableDocument()
        let mesh = GLTFTriangleMesh(positions: [SIMD3(-0.5, -0.5, 0), SIMD3(0.5, -0.5, 0), SIMD3(0, 0.5, 0)],
                                    indices: [0, 1, 2])
        let nodeIndex = try document.addMesh(mesh, name: "plate")

        let entity = try await GLTFEntityLoader(withData: try document.serialize()).loadEntity()

        #expect(entity.sceneIndex == 0)
        #expect(entity.entity(forNodeAt: nodeIndex.rawValue)?.name == "plate")
    }

    /// The loader keeps no scene cache, so each load is an independently animatable copy
    /// with meshes and joint entities of its own. Its mesh templates are only cloned from,
    /// so a load borrows the meshes its entity draws from the pool and no more.
    @Test
    func testReloadingASceneReusesItsMeshesAndBindsItsOwnJoints() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        let loader = try GLTFEntityLoader(withData: TestSupport.seedSanData, shaders: [])
        let first = try await loader.loadEntity()
        let second = try await loader.loadEntity()

        #expect(!(first is VRMEntity))
        #expect(first.sceneIndex == first.gltf.scene)
        let nodeCount = first.gltf.nodes.count
        #expect(nodeCount > 0)
        var mappedCount = 0
        for index in 0..<nodeCount {
            guard let node = first.entity(forNodeAt: index) else { continue }
            mappedCount += 1
            #expect(node.components[GLTFNodeComponent.self]?.nodeIndex == index)
        }
        #expect(mappedCount > 0)
        #expect(first.entity(forNodeAt: nodeCount) == nil)
        #expect(first.entity(forNodeAt: -1) == nil)

        #expect(first !== second)
        #expect(first.entity(forNodeAt: 1) !== second.entity(forNodeAt: 1))
        #expect(second.hasRuntimeBindings)
        #expect(!second.skinBindings.isEmpty)
        #expect(first.skinBindings.count == second.skinBindings.count)
        for (old, new) in zip(first.skinBindings, second.skinBindings) {
            #expect(old.modelEntity !== new.modelEntity)
            #expect(old.modelEntity.model?.mesh !== new.modelEntity.model?.mesh)
            #expect(old.deformedMesh?.source === new.deformedMesh?.source)
            #expect(new.deformedMesh?.jointTransforms != nil)
        }
        #expect(!loader.resources.meshTemplates.isEmpty)
        for template in loader.resources.meshTemplates.values {
            #expect(template.modelEntitiesInHierarchy.allSatisfy { $0.model == nil && $0.deformedMesh == nil })
        }
        let borrowed = [first, second].map { entity in
            entity.modelEntitiesInHierarchy.compactMap { $0.deformedMesh.map { ObjectIdentifier($0.lowLevelMesh) } }
        }
        #expect(borrowed[0].count == first.modelEntitiesInHierarchy.count)
        #expect(Set(borrowed[0]).count == borrowed[0].count)
        #expect(borrowed[1].count == borrowed[0].count)
        #expect(Set(borrowed[0]).isDisjoint(with: borrowed[1]))
        for (entity, other) in [(first, second), (second, first)] {
            let binding = try #require(entity.skinBindings.first)
            let joints = binding.jointNodes.compactMap(entity.entity(forNodeAt:))
            #expect(!joints.isEmpty && joints.count == binding.jointNodes.count)
            #expect(joints.allSatisfy { TestSupport.isDescendant($0, of: entity) })
            #expect(joints.allSatisfy { !TestSupport.isDescendant($0, of: other) })
        }
    }

    /// glTF sizes `node.weights` and `mesh.weights` by the mesh's morph target count;
    /// a different length is not a partial pose to apply as far as it goes.
    @Test
    func testMorphWeightsOfTheWrongLengthFailTheLoad() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        let gltf = try GLTFDocument(data: TestSupport.seedSanData).gltf
        let morphed = gltf.nodes.enumerated().compactMap { index, node -> (Int, Int, Int)? in
            guard let meshIndex = node.mesh,
                  let targets = gltf.meshes[meshIndex].primitives.first?.targets,
                  !targets.isEmpty else { return nil }
            return (index, meshIndex, targets.count)
        }
        let (nodeIndex, meshIndex, targetCount) = try #require(morphed.first)

        func weighted(_ count: Int, key: String, of collection: String, at index: Int) throws -> Data {
            try TestSupport.modifiedSeedSanData(name: "\(collection) \(count) weights") { json in
                var elements = json.objects(collection)
                guard elements.indices.contains(index) else {
                    throw VRMError.dataInconsistent("missing \(collection)")
                }
                elements[index][key] = .array([JSONValue](repeating: .double(0.5), count: count))
                json[collection] = .objects(elements)
            }
        }

        let shortNodeWeights = try weighted(targetCount - 1, key: "weights", of: "nodes", at: nodeIndex)
        await #expect(throws: VRMError.self) { try await GLTFEntityLoader(withData: shortNodeWeights).loadEntity() }

        let longMeshWeights = try weighted(targetCount + 1, key: "weights", of: "meshes", at: meshIndex)
        await #expect(throws: VRMError.self) { try await GLTFEntityLoader(withData: longMeshWeights).loadEntity() }

        let exact = try weighted(targetCount, key: "weights", of: "nodes", at: nodeIndex)
        let binding = try #require(try await GLTFEntityLoader(withData: exact, shaders: []).loadEntity().morphBindings[nodeIndex])
        #expect(binding.modelEntities.allSatisfy { $0.deformedMesh?.blendShapeWeights.count == targetCount })
        #expect(binding.modelEntities.contains { modelEntity in
            modelEntity.deformedMesh?.blendShapeWeights.first.map { abs($0 - 0.5) < 0.0001 } ?? false
        })
    }

#if !os(visionOS)
    @Test
    func testGenericLoadRendersMToonFromGLTFExtension() throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        // Seed-san's materials carry VRMC_materials_mtoon as a plain glTF material
        // extension, so the generic loader renders them as MToon too.
        let loader = try GLTFEntityLoader(withData: TestSupport.seedSanData)
        let material = try loader.material(withMaterialIndex: 0)
        #expect(material is CustomMaterial, TestSupport.expectedCustomMaterialMessage)
    }
#endif

    /// Textures whose only image is a WebP one (`EXT_texture_webp` required) load, decoded by
    /// ImageIO.
    @Test
    func testTexturesRequiringWebPLoad() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        let data = try VRMSampleAsset.seedSan.rewritingJSON { json in
            WebPFixture.pointTextures(of: &json, keepsFallback: false)
        }
        _ = try await GLTFEntityLoader(withData: data).loadEntity()
        _ = try await VRMEntityLoader(withData: data).loadEntity()
    }

    /// A VRM is held to `extensionsRequired` as any other glTF is.
    @Test
    func testUnsupportedRequiredExtensionFailsTheLoad() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        let modified = try TestSupport.modifiedSeedSanData(name: "unsupported required extension") { json in
            json["extensionsRequired"] = ["FAKE_required_extension"]
        }

        await #expect(throws: VRMError.self) {
            _ = try await GLTFEntityLoader(withData: modified).loadEntity()
        }
        await #expect(throws: VRMError.self) {
            _ = try await VRMEntityLoader(withData: modified).loadEntity()
        }
    }

    /// A spec version the loader does not model reads as no spring bones at all, which
    /// `extensionsRequired` rules out.
    @Test
    func testRequiredSpringBonesOfAnUnreadSpecVersionFailTheLoad() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        func requiringSpringBones(specVersion: String) throws -> Data {
            try TestSupport.modifiedSeedSanData(name: "required VRMC_springBone \(specVersion)") { json in
                json["extensionsRequired"] = ["VRMC_springBone"]
                var extensions = json.object("extensions") ?? [:]
                var springBone = extensions.object("VRMC_springBone") ?? [:]
                springBone.set("specVersion", specVersion)
                extensions.set("VRMC_springBone", springBone)
                json.set("extensions", extensions)
            }
        }
        let modeled = try requiringSpringBones(specVersion: "1.0")
        let unmodeled = try requiringSpringBones(specVersion: "999.0")

        _ = try await VRMEntityLoader(withData: modeled, shaders: []).loadEntity()
        await #expect(throws: VRMError.self) {
            _ = try await VRMEntityLoader(withData: unmodeled).loadEntity()
        }
    }

    /// `VRMC_node_constraint` states its spec version per node, so what the load reads of
    /// it is a question the nodes answer one by one.
    @Test
    func testRequiredNodeConstraintsOfAnUnreadSpecVersionFailTheLoad() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        func requiringNodeConstraints(specVersion: String) throws -> Data {
            try VRMSampleAsset.vrm1ConstraintTwist.rewritingJSON { json in
                json["extensionsRequired"] = ["VRMC_node_constraint"]
                json.set("nodes", json.objects("nodes").map { node in
                    guard var extensions = node.object("extensions"),
                          var constraint = extensions.object("VRMC_node_constraint") else { return node }
                    constraint.set("specVersion", specVersion)
                    extensions.set("VRMC_node_constraint", constraint)
                    var node = node
                    node.set("extensions", extensions)
                    return node
                })
            }
        }
        let modeled = try requiringNodeConstraints(specVersion: "1.0")
        let unmodeled = try requiringNodeConstraints(specVersion: "999.0")

        _ = try await VRMEntityLoader(withData: modeled, shaders: []).loadEntity()
        await #expect(throws: VRMError.self) {
            _ = try await VRMEntityLoader(withData: unmodeled).loadEntity()
        }
    }

    /// VRM 0.x states its spring bones inside `VRM` and knows no node constraints, so a
    /// 0.x model requiring either 1.0 extension requires one nothing reads off it.
    @Test(arguments: ["VRMC_springBone", "VRMC_node_constraint"])
    func testAVRM0ModelRequiringAVRM1ExtensionFailsTheLoad(name: String) async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        let modified = try VRMSampleAsset.aliciaSolid.rewritingJSON { json in
            json["extensionsRequired"] = .strings([name])
        }

        await #expect(throws: VRMError.self) {
            _ = try await VRMEntityLoader(withData: modified).loadEntity()
        }
    }

    /// Hand-written: every glTF-Sample-Assets model with a sparse accessor is CC-BY-4.0,
    /// which the test assets avoid.
    @Test
    func testSparseAccessorSubstitutesPositions() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        // A triangle whose third vertex is (0, 1, 0) in the base buffer and is replaced
        // by (0, 5, 0) through the accessor's sparse substitution.
        var buffer = Data()
        let indicesOffset = buffer.count
        buffer.appendLittleEndian([0, 1, 2])
        buffer.append(contentsOf: [0, 0]) // pad to a 4 byte boundary
        let positionsOffset = buffer.count
        buffer.append(Data(littleEndianFloats: [0, 0, 0, 1, 0, 0, 0, 1, 0]))
        let sparseIndicesOffset = buffer.count
        buffer.appendLittleEndian([2])
        buffer.append(contentsOf: [0, 0])
        let sparseValuesOffset = buffer.count
        buffer.append(Data(littleEndianFloats: [0, 5, 0]))

        let json = """
        {
            "asset": {"version": "2.0"},
            "scene": 0,
            "scenes": [{"nodes": [0]}],
            "nodes": [{"mesh": 0}],
            "meshes": [{"primitives": [{"attributes": {"POSITION": 1}, "indices": 0}]}],
            "buffers": [{"uri": "data:application/octet-stream;base64,\(buffer.base64EncodedString())", "byteLength": \(buffer.count)}],
            "bufferViews": [
                {"buffer": 0, "byteOffset": \(indicesOffset), "byteLength": 6},
                {"buffer": 0, "byteOffset": \(positionsOffset), "byteLength": 36},
                {"buffer": 0, "byteOffset": \(sparseIndicesOffset), "byteLength": 2},
                {"buffer": 0, "byteOffset": \(sparseValuesOffset), "byteLength": 12}
            ],
            "accessors": [
                {"bufferView": 0, "componentType": 5123, "count": 3, "type": "SCALAR"},
                {
                    "bufferView": 1, "componentType": 5126, "count": 3, "type": "VEC3",
                    "min": [0, 0, 0], "max": [1, 5, 0],
                    "sparse": {
                        "count": 1,
                        "indices": {"bufferView": 2, "componentType": 5123},
                        "values": {"bufferView": 3}
                    }
                }
            ]
        }
        """

        let entity = try await GLTFEntityLoader(withData: Data(json.utf8)).loadEntity()
        let positions = try #require(entity.modelEntitiesInHierarchy.first?.gltfMeshGeometry?.positions)

        #expect(positions.count == 3)
        #expect(positions[2].isApproximatelyEqual(to: SIMD3<Float>(0, 5, 0)))
        #expect(positions[1].isApproximatelyEqual(to: SIMD3<Float>(1, 0, 0)))
    }

    /// A material whose textures sample UV set 1 gets TEXCOORD_1 as the mesh's single
    /// RealityKit UV channel. Hand-written: MultiUVTest is CC-BY-4.0.
    @Test
    func testMaterialSamplingUVSet1SelectsTEXCOORD1() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        var buffer = Data(littleEndianFloats: [0, 0, 0, 1, 0, 0, 0, 1, 0])  // POSITION
        let uv0Offset = buffer.count
        buffer.append(Data(littleEndianFloats: [0, 0, 0, 0, 0, 0]))         // TEXCOORD_0
        let uv1Offset = buffer.count
        buffer.append(Data(littleEndianFloats: [0.25, 0.75, 0.5, 0.75, 0.25, 0.5]))  // TEXCOORD_1
        let whitePixelPNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4//8/AAX+Av4N70a4AAAAAElFTkSuQmCC"

        let json = """
        {
            "asset": {"version": "2.0"},
            "scene": 0,
            "scenes": [{"nodes": [0]}],
            "nodes": [{"mesh": 0}],
            "meshes": [{"primitives": [{
                "attributes": {"POSITION": 0, "TEXCOORD_0": 1, "TEXCOORD_1": 2},
                "material": 0
            }]}],
            "materials": [{"pbrMetallicRoughness": {"baseColorTexture": {"index": 0, "texCoord": 1}}}],
            "textures": [{"source": 0}],
            "images": [{"uri": "data:image/png;base64,\(whitePixelPNG)"}],
            "buffers": [{"uri": "data:application/octet-stream;base64,\(buffer.base64EncodedString())", "byteLength": \(buffer.count)}],
            "bufferViews": [
                {"buffer": 0, "byteOffset": 0, "byteLength": 36},
                {"buffer": 0, "byteOffset": \(uv0Offset), "byteLength": 24},
                {"buffer": 0, "byteOffset": \(uv1Offset), "byteLength": 24}
            ],
            "accessors": [
                {"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3", "min": [0, 0, 0], "max": [1, 1, 0]},
                {"bufferView": 1, "componentType": 5126, "count": 3, "type": "VEC2"},
                {"bufferView": 2, "componentType": 5126, "count": 3, "type": "VEC2"}
            ]
        }
        """

        let entity = try await GLTFEntityLoader(withData: Data(json.utf8)).loadEntity()
        let uvs = try #require(entity.modelEntitiesInHierarchy.first?.gltfMeshGeometry?.texcoords)

        #expect(uvs.count == 3)
        // RealityKit's UV origin is bottom-left, so the loader flips V and the
        // TEXCOORD_1 values arrive as (u, 1 - v).
        #expect(uvs[0].isApproximatelyEqual(to: SIMD2<Float>(0.25, 0.25)))
        #expect(uvs[1].isApproximatelyEqual(to: SIMD2<Float>(0.5, 0.25)))
        #expect(uvs[2].isApproximatelyEqual(to: SIMD2<Float>(0.25, 0.5)))
    }

    /// glTF's final metallic / roughness is the sampled texture channel times the factor,
    /// so a texture must not drop the factors.
    @Test
    func testMetallicRoughnessTextureKeepsItsFactors() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        let loader = try TestSupport.loader(.simpleTexture) { json in
            var materials = json.objects("materials")
            guard !materials.isEmpty else { return }
            materials[0]["pbrMetallicRoughness"] = [
                "baseColorTexture": ["index": 0],
                "metallicRoughnessTexture": ["index": 0],
                "metallicFactor": 0.25,
                "roughnessFactor": 0.75
            ]
            json["materials"] = .objects(materials)
        }
        _ = try await loader.loadEntity()

        let material = try #require(try loader.material(withMaterialIndex: 0) as? PhysicallyBasedMaterial)
        #expect(material.metallic.texture != nil)
        #expect(material.roughness.texture != nil)
        #expect(material.metallic.scale.isApproximatelyEqual(to: 0.25))
        #expect(material.roughness.scale.isApproximatelyEqual(to: 0.75))
    }

    /// A primitive without a material renders with glTF's default material: a lit white
    /// PBR one, not an unlit fill.
    @Test
    func testPrimitiveWithoutAMaterialRendersAsLitPBR() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        let entity = try await TestSupport.loadEntity(.triangle)

        let model = try #require(entity.modelEntitiesInHierarchy.first?.components[ModelComponent.self])
        let material = try #require(model.materials.first as? PhysicallyBasedMaterial)
        #expect(material.metallic.scale.isApproximatelyEqual(to: 1))
        #expect(material.roughness.scale.isApproximatelyEqual(to: 1))
    }

    /// RealityKit meshes render triangles only, so a POINTS or LINES primitive is skipped:
    /// the node it hangs on still loads, it just draws nothing.
    @Test
    func testNonTriangledPrimitivesAreSkippedWithoutFailingTheLoad() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        for mode in [0, 1, 2, 3] {  // POINTS, LINES, LINE_LOOP, LINE_STRIP
            let loader = try TestSupport.loader(.triangle) { json in
                var meshes = json.objects("meshes")
                var primitives = meshes.first?.objects("primitives") ?? []
                guard !primitives.isEmpty else {
                    throw VRMError.dataInconsistent("Missing Triangle fixture primitives")
                }
                primitives[0]["mode"] = .int(mode)
                meshes[0]["primitives"] = .objects(primitives)
                json["meshes"] = .objects(meshes)
            }
            let entity = try await loader.loadEntity()

            #expect(entity.modelEntitiesInHierarchy.isEmpty)
            #expect(entity.entity(forNodeAt: 0) != nil)
        }
        await #expect(try !TestSupport.loadEntity(.triangle).modelEntitiesInHierarchy.isEmpty)
    }

    /// A glTF texture is an image plus a sampler, and only the image decides the decoded
    /// resource, so two textures over one image share one.
    @Test
    func testTexturesOverOneImageShareTheDecodedResource() throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        let data = try TestSupport.modifiedSeedSanData(name: "second sampler") { json in
            var duplicate = json.objects("textures")[0]
            duplicate["sampler"] = .int(json.count("samplers"))
            json["samplers"] = .objects(json.objects("samplers") + [["wrapS": .int(33071)]])
            json["textures"] = .objects(json.objects("textures") + [duplicate])
        }

        let loader = try GLTFEntityLoader(withData: data)
        let duplicate = (loader.document.gltf.textures.count) - 1
        #expect(try loader.texture(withTextureIndex: 0) === loader.texture(withTextureIndex: duplicate))
        #expect(try loader.sampler(withTextureIndex: 0) != loader.sampler(withTextureIndex: duplicate))
    }

    /// An asset of one scene has no default to name, but one holding several and naming
    /// none says nothing about which to draw.
    @Test
    func testLoadingAnAssetWithoutADefaultSceneNeedsAnExplicitIndex() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        let single = try TestSupport.loader(.triangle) { json in
            json.removeValue(forKey: "scene")
        }
        #expect(single.document.gltf.scene == nil)
        await #expect(throws: Never.self) { try await single.loadEntity() }

        let several = try TestSupport.loader(.triangle) { json in
            json.removeValue(forKey: "scene")
            json["scenes"] = .objects(json.objects("scenes") + [[:]])
        }
        await #expect(throws: VRMError.self) { try await several.loadEntity() }
        await #expect(throws: Never.self) { try await several.loadEntity(withSceneIndex: 0) }
    }

    /// A node states its transform as TRS or as a 16-value column-major `matrix`, and one
    /// carrying the matrix places its mesh from it.
    @Test
    func testNodeMatrixIsReadAsItsLocalTransform() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        let entity = try await TestSupport.loader(.triangle) { json in
            json["nodes"] = [["mesh": 0, "matrix": [2, 0, 0, 0, 0, 2, 0, 0, 0, 0, 2, 0, 1, 2, 3, 1]]]
        }.loadEntity()

        let node = try #require(entity.entity(forNodeAt: 0))
        #expect(node.transform.translation.isApproximatelyEqual(to: SIMD3<Float>(1, 2, 3)))
        #expect(node.transform.scale.isApproximatelyEqual(to: SIMD3<Float>(2, 2, 2)))

        // Any other length fails the parse.
        #expect(throws: VRMError.self) {
            try TestSupport.loader(.triangle) { json in
                json["nodes"] = [["mesh": 0, "matrix": [1, 0, 0, 0]]]
            }
        }
    }

    /// glTF node hierarchies are forests, and `scene.nodes` names their roots.
    enum MalformedHierarchy: CaseIterable {
        /// Would recurse forever.
        case cyclic
        /// Is neither renderable as a tree nor valid glTF.
        case nodeWithTwoParents
        /// Attaching the root would reparent it, making the hierarchy depend on the order
        /// `scene.nodes` lists them in.
        case sceneRootThatIsAlreadyAChild

        var nodes: JSONValue {
            switch self {
            case .cyclic: [["children": [1]], ["children": [0]]]
            case .nodeWithTwoParents: [["children": [2]], ["children": [2]], ["mesh": 0]]
            case .sceneRootThatIsAlreadyAChild: [["children": [1]], ["mesh": 0]]
            }
        }

        var sceneRoots: JSONValue {
            switch self {
            case .cyclic: [0]
            case .nodeWithTwoParents, .sceneRootThatIsAlreadyAChild: [0, 1]
            }
        }
    }

    @Test(arguments: MalformedHierarchy.allCases)
    func testMalformedNodeHierarchyFailsTheLoad(_ hierarchy: MalformedHierarchy) async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        let loader = try TestSupport.loader(.triangle) { json in
            json["nodes"] = hierarchy.nodes
            json["scenes"] = [["nodes": hierarchy.sceneRoots]]
        }

        await #expect(throws: VRMError.self) { try await loader.loadEntity() }
    }

    /// An asset requiring `KHR_texture_transform` asks for a render this loader cannot
    /// produce once a material's textures differ in what RealityKit holds one of.
    enum TextureTransformDivergence: CaseIterable {
        /// RealityKit gives a material one UV transform.
        case scale
        /// A mesh carries one UV channel.
        case texCoord

        var key: String {
            switch self {
            case .scale: "scale"
            case .texCoord: "texCoord"
            }
        }

        var baseColorValue: JSONValue {
            switch self {
            case .scale: [2.0, 2.0]
            case .texCoord: 0
            }
        }

        var divergingValue: JSONValue {
            switch self {
            case .scale: [3.0, 3.0]
            case .texCoord: 1
            }
        }
    }

    @Test(arguments: TextureTransformDivergence.allCases)
    func testRequiredTextureTransformBeyondOnePerMaterialFailsTheLoad(_ divergence: TextureTransformDivergence) async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        func loader(emissiveValue: JSONValue) throws -> GLTFEntityLoader {
            try TestSupport.loader(.simpleTexture) { json in
                let texture: (JSONValue) -> JSONValue = { value in
                    ["index": 0, "extensions": ["KHR_texture_transform": .object([divergence.key: value])]]
                }
                json["extensionsUsed"] = ["KHR_texture_transform"]
                json["extensionsRequired"] = ["KHR_texture_transform"]
                json["materials"] = [[
                    "pbrMetallicRoughness": ["baseColorTexture": texture(divergence.baseColorValue)],
                    "emissiveTexture": texture(emissiveValue)
                ]]
            }
        }

        _ = try await loader(emissiveValue: divergence.baseColorValue).loadEntity()
        await #expect(throws: VRMError.self) { try await loader(emissiveValue: divergence.divergingValue).loadEntity() }
    }

    /// Skin joints index the joint arrays positionally, so a missing or out-of-range
    /// joint throws rather than trapping.
    @Test
    func testMalformedSkinJointsFailTheLoad() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        for joints in [[], [99]] {
            await #expect(throws: VRMError.self, "joints \(joints) must not load") {
                try await Self.simpleSkinLoader(joints: joints).loadEntity()
            }
        }
    }

    /// glTF has a skin's joints be unique, but exporters write a node twice and UniVRM
    /// loads it, so it skins as two joints that move together.
    @Test
    func testASkinNamingANodeTwiceLoads() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        _ = try await Self.simpleSkinLoader(joints: [1, 1]).loadEntity()
        _ = try await Self.simpleSkinLoader(joints: [2, 1, 2]).loadEntity()
    }

    @available(iOS 18.0, macOS 15.0, visionOS 2.0, *)
    private static func simpleSkinLoader(joints: [Int]) throws -> GLTFEntityLoader {
        try TestSupport.loader(.simpleSkin) { json in
            var skins = json.objects("skins")
            guard !skins.isEmpty else { return }
            skins[0]["joints"] = .numbers(joints)
            skins[0].removeValue(forKey: "inverseBindMatrices")
            json["skins"] = .objects(skins)
        }
    }

    /// VRM meshes put the morph targets on a single primitive and the VRM loader shares
    /// them across the rest, which the plain glTF loader must not do.
    @Test
    func testVRMSharesMorphTargetsAcrossPrimitivesButPlainGLTFDoesNot() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        // Primitives merge into the slots of one mesh, so the sharing shows as
        // how many slots carry blend shapes, not as extra entities.
        func morphablePartCount(_ entity: Entity) -> Int {
            entity.modelEntitiesInHierarchy
                .compactMap(\.gltfMeshGeometry)
                .flatMap(\.slots)
                .count(where: \.hasBlendShapes)
        }
        // AliciaSolid names no default scene, so the plain loader is given one.
        let vrm = try await VRMEntityLoader(withData: TestSupport.aliciaSolidData).loadEntity()
        let plain = try await GLTFEntityLoader(withData: TestSupport.aliciaSolidData).loadEntity(withSceneIndex: 0)

        #expect(morphablePartCount(vrm) > morphablePartCount(plain))
    }

    /// A degenerate triangle keeps the zero normal `flatNormals()` leaves it, and the
    /// tangent basis a normal map asks for must not turn that into NaN.
    @Test
    func testDegenerateTriangleUnderANormalMapKeepsTheTangentBasisFinite() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        // The fixture's index buffer lives in its .bin, so the degenerate triangle
        // arrives through a buffer of its own.
        var degenerateIndices = Data()
        degenerateIndices.appendLittleEndian([0, 0, 1, 0, 1, 2])
        let loader = try TestSupport.loader(.simpleTexture) { json in
            var buffers = json.objects("buffers")
            var bufferViews = json.objects("bufferViews")
            var accessors = json.objects("accessors")
            var materials = json.objects("materials")
            guard !buffers.isEmpty, !bufferViews.isEmpty, !accessors.isEmpty, !materials.isEmpty else {
                throw VRMError.dataInconsistent("unexpected SimpleTexture layout")
            }
            buffers.append([
                "uri": .string("data:application/octet-stream;base64,\(degenerateIndices.base64EncodedString())"),
                "byteLength": .int(degenerateIndices.count)
            ])
            bufferViews.append([
                "buffer": .int(buffers.count - 1),
                "byteOffset": 0,
                "byteLength": .int(degenerateIndices.count)
            ])
            accessors[0]["bufferView"] = .int(bufferViews.count - 1)
            materials[0]["normalTexture"] = ["index": 0]
            json["buffers"] = .objects(buffers)
            json["bufferViews"] = .objects(bufferViews)
            json["accessors"] = .objects(accessors)
            json["materials"] = .objects(materials)
        }

        let entity = try await loader.loadEntity()
        let geometry = try #require(entity.modelEntitiesInHierarchy.first?.gltfMeshGeometry)
        let tangents = geometry.tangents
        let bitangents = geometry.bitangents

        #expect(tangents.count == 6)
        #expect(tangents.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite })
        #expect(bitangents.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite })
    }

    /// glTF flat shades a primitive that ships no NORMAL, so the shared vertices of two
    /// folded triangles must not average into one smooth normal.
    @Test
    func testPrimitiveWithoutNORMALIsFlatShaded() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        // Two triangles sharing the edge (0,0,0)-(1,0,0): one in the z = 0 plane facing
        // +z, one in the y = 0 plane facing +y.
        var buffer = Data()
        let indicesOffset = buffer.count
        buffer.appendLittleEndian([0, 1, 2, 0, 3, 1])
        let positionsOffset = buffer.count
        buffer.append(Data(littleEndianFloats: [0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1]))

        let json = """
        {
            "asset": {"version": "2.0"},
            "scene": 0,
            "scenes": [{"nodes": [0]}],
            "nodes": [{"mesh": 0}],
            "meshes": [{"primitives": [{"attributes": {"POSITION": 1}, "indices": 0}]}],
            "buffers": [{"uri": "data:application/octet-stream;base64,\(buffer.base64EncodedString())", "byteLength": \(buffer.count)}],
            "bufferViews": [
                {"buffer": 0, "byteOffset": \(indicesOffset), "byteLength": 12},
                {"buffer": 0, "byteOffset": \(positionsOffset), "byteLength": 48}
            ],
            "accessors": [
                {"bufferView": 0, "componentType": 5123, "count": 6, "type": "SCALAR"},
                {"bufferView": 1, "componentType": 5126, "count": 4, "type": "VEC3", "min": [0, 0, 0], "max": [1, 1, 1]}
            ]
        }
        """

        let entity = try await GLTFEntityLoader(withData: Data(json.utf8)).loadEntity()
        let geometry = try #require(entity.modelEntitiesInHierarchy.first?.gltfMeshGeometry)
        let normals = geometry.normals

        // Flat shading needs a vertex per triangle corner.
        #expect(geometry.positions.count == 6)
        #expect(normals.count == 6)
        for normal in normals[0..<3] {
            #expect(normal.isApproximatelyEqual(to: SIMD3<Float>(0, 0, 1)))
        }
        for normal in normals[3..<6] {
            #expect(normal.isApproximatelyEqual(to: SIMD3<Float>(0, 1, 0)))
        }
    }

    /// RealityKit's normal parameter has no scale beside its texture, so
    /// `normalTexture.scale` is baked into the map: x and y scale, then the
    /// vector is renormalized.
    @Test
    func testNormalTextureScaleIsBakedIntoTheMap() throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        // (0, 0, 1) straight up, and a normal tilted 45° toward +x.
        let source = try Self.image(rgb: [[128, 128, 255], [218, 128, 218]])

        let unchanged = try Self.pixels(of: GLTFSceneBuilder.scaledNormalImage(source, scale: 1))
        #expect(unchanged[0] == [128, 128, 255])
        #expect(unchanged[1] == [218, 128, 218])

        let flattened = try Self.pixels(of: GLTFSceneBuilder.scaledNormalImage(source, scale: 0))
        // With nothing left of x and y, every texel is the neutral normal.
        #expect(flattened[0] == [128, 128, 255])
        #expect(flattened[1] == [128, 128, 255])

        // Half the tilt: x drops from 0.71 to 0.45 once renormalized.
        let halved = try Self.pixels(of: GLTFSceneBuilder.scaledNormalImage(source, scale: 0.5))
        #expect(halved[0] == [128, 128, 255])
        #expect(halved[1] == [185, 128, 242])
    }

    /// `occlusionTexture.strength` blends the sampled occlusion toward "no
    /// occlusion", which RealityKit's ambient occlusion parameter cannot express
    /// on its own either.
    @Test
    func testOcclusionTextureStrengthIsBakedIntoTheMap() throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        // Fully occluded, half occluded and unoccluded texels.
        let source = try Self.image(rgb: [[0, 0, 0], [128, 0, 0], [255, 0, 0]])

        let unchanged = try Self.pixels(of: GLTFSceneBuilder.weakenedOcclusionImage(source, strength: 1))
        #expect(unchanged.map(\.first) == [0, 128, 255])

        let halved = try Self.pixels(of: GLTFSceneBuilder.weakenedOcclusionImage(source, strength: 0.5))
        #expect(halved.map(\.first) == [128, 192, 255])

        let disabled = try Self.pixels(of: GLTFSceneBuilder.weakenedOcclusionImage(source, strength: 0))
        #expect(disabled.map(\.first) == [255, 255, 255])
    }

    /// A row of 8-bit RGB texels as a `CGImage`.
    private static func image(rgb: [[UInt8]]) throws -> CGImage {
        let bytes: [UInt8] = rgb.flatMap { $0 + [255] }
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        return try #require(CGImage(width: rgb.count,
                                    height: 1,
                                    bitsPerComponent: 8,
                                    bitsPerPixel: 32,
                                    bytesPerRow: rgb.count * 4,
                                    space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                    provider: provider,
                                    decode: nil,
                                    shouldInterpolate: false,
                                    intent: .defaultIntent))
    }

    /// The image's texels as `[r, g, b]` rows.
    private static func pixels(of image: CGImage) throws -> [[UInt8]] {
        var bytes = [UInt8](repeating: 0, count: image.width * 4)
        try bytes.withUnsafeMutableBytes { raw in
            let context = try #require(CGContext(data: raw.baseAddress,
                                                 width: image.width,
                                                 height: 1,
                                                 bitsPerComponent: 8,
                                                 bytesPerRow: image.width * 4,
                                                 space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: 1))
        }
        return (0..<image.width).map { Array(bytes[$0 * 4 ..< $0 * 4 + 3]) }
    }

    /// Only the clones of an unskinned mesh join the scene, so a VRM 0.x
    /// blend-shape bind has to drive those, not the template they came from.
    @Test
    func testVRM0BlendShapeOnAnUnskinnedMeshDrivesTheSceneEntity() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        // AliciaSolid's blend-shape meshes are skinned, so one is unskinned here
        // to reach the clone path.
        let modified = try TestSupport.modifiedAliciaSolidData(name: "unskinned blend shape mesh") { json in
            guard let vrm = json.object("extensions")?.object("VRM"),
                  let master = vrm.object("blendShapeMaster") else {
                throw VRMError.dataInconsistent("Missing AliciaSolid blend shape fixture data")
            }
            let groups = master.objects("blendShapeGroups")
            guard let bind = groups.lazy.compactMap({ $0.objects("binds").first }).first,
                  let meshIndex = bind.int("mesh") else {
                throw VRMError.dataInconsistent("Missing AliciaSolid blend shape fixture data")
            }
            var nodes = json.objects("nodes")
            for index in nodes.indices where nodes[index].int("mesh") == meshIndex {
                nodes[index]["skin"] = nil
            }
            json["nodes"] = .objects(nodes)
        }

        let vrmEntity = try await VRMEntityLoader(withData: modified, shaders: TestSupport.noOutlineShaders).loadEntity()
        let instance = try #require(vrmEntity.instance)
        let clip = try #require(vrmEntity.vrm.expressionClips.first { clip in
            clip.morphBinds.contains { $0.weight > 0 }
        })
        let binding = try #require(clip.morphBinds.first { $0.weight > 0 })
        guard case .mesh(let meshIndex) = binding.target else {
            throw VRMError.dataInconsistent("A VRM 0.x bind names a mesh")
        }
        let node = try #require(vrmEntity.gltf.nodes.firstIndex { $0.mesh == meshIndex })
        let meshes = try #require(vrmEntity.morphBindings[node]?.modelEntities)
        #expect(!meshes.isEmpty)
        #expect(meshes.allSatisfy { TestSupport.isDescendant($0, of: vrmEntity) })

        instance.setExpressions([clip.key: 1])
        #expect(meshes.allSatisfy { TestSupport.morphWeight(in: $0, targetIndex: binding.index) == 1 })
    }

    @Test
    func testScenesSharingNodesLoadIndependentEntityGraphs() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        // A second scene referencing the same root nodes. Entity instances
        // cannot be shared between scenes, so each load must build its own.
        let modified = try TestSupport.modifiedSeedSanData(name: "duplicated-scene") { json in
            var scenes = json.objects("scenes")
            guard let first = scenes.first else {
                throw VRMError.dataInconsistent("Missing Seed-san scene fixture data")
            }
            scenes.append(first)
            json["scenes"] = .objects(scenes)
        }
        let loader = try VRMEntityLoader(withData: modified, shaders: TestSupport.noOutlineShaders)

        let firstScene = try await loader.loadEntity(withSceneIndex: 0)
        let firstSceneInstance = try #require(firstScene.instance)
        let secondScene = try await loader.loadEntity(withSceneIndex: 1)

        #expect(firstScene !== secondScene)
        #expect(!firstScene.children.isEmpty)
        #expect(firstScene.children.count == secondScene.children.count)
        let firstModels = Set(TestSupport.modelEntities(in: firstScene).map(ObjectIdentifier.init))
        let secondModels = Set(TestSupport.modelEntities(in: secondScene).map(ObjectIdentifier.init))
        #expect(!firstModels.isEmpty)
        #expect(firstModels.count == secondModels.count)
        #expect(firstModels.isDisjoint(with: secondModels))

        firstSceneInstance.setExpressions([.preset(.happy): 1])
        #expect(TestSupport.morphWeight(in: firstScene, targetIndex: 33) == 1)
        #expect(TestSupport.morphWeight(in: secondScene, targetIndex: 33) == 0)
    }
}
#endif
