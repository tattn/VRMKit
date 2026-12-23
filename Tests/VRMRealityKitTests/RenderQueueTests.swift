#if canImport(RealityKit)
import Foundation
import RealityKit
import Testing
import VRMKit
import VRMTestSupport
@testable import VRMRealityKit

/// The draw order of a mesh's blended materials: where each material lands on
/// Unity's render-queue scale, and the model entities the loader splits a mesh
/// into so that RealityKit keeps that order.
@Suite
@MainActor
struct RenderQueueTests {
    /// Seed-san's `head` mesh: the two eye materials it draws over `body_bake`.
    private static let opaqueEye = 3
    private static let blendedEye = 4

    @Test
    func testMToonQueueIsTheBlendModeBasePlusTheOffset() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        let authored = try VRMEntityLoader(withData: TestSupport.seedSanData)
        #expect(try authored.shadedMaterial(withMaterialIndex: Self.blendedEye).renderQueue == 3000)
        #expect(try authored.shadedMaterial(withMaterialIndex: Self.opaqueEye).renderQueue == nil)

        let offset = try TestSupport.modifiedSeedSanMToonExtension(name: "queue-offset", index: Self.blendedEye) { mtoon in
            mtoon["renderQueueOffsetNumber"] = -3
        }
        #expect(try VRMEntityLoader(withData: offset).shadedMaterial(withMaterialIndex: Self.blendedEye).renderQueue == 2997)

        let zWrite = try TestSupport.modifiedSeedSanMToonExtension(name: "queue-zwrite", index: Self.blendedEye) { mtoon in
            mtoon["transparentWithZWrite"] = true
            mtoon["renderQueueOffsetNumber"] = 2
        }
        #expect(try VRMEntityLoader(withData: zWrite).shadedMaterial(withMaterialIndex: Self.blendedEye).renderQueue == 2503)
    }

    /// VRM 0.x records Unity's queue outright, for MToon and any other shader.
    @Test
    func testVRM0QueueIsTheRecordedOne() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        // AliciaSolid's `Alicia_other` is an UnlitTransparent at Unity's default queue.
        let transparentOther = 5
        let authored = try VRMEntityLoader(withData: TestSupport.aliciaSolidData)
        #expect(try authored.shadedMaterial(withMaterialIndex: transparentOther).renderQueue == 3000)
        #expect(try authored.shadedMaterial(withMaterialIndex: 0).renderQueue == nil)

        let raised = try TestSupport.modifiedAliciaSolidData(name: "queue-3500") { json in
            var extensions = json.object("extensions") ?? [:]
            var vrm = extensions.object("VRM") ?? [:]
            var properties = vrm.objects("materialProperties")
            properties[transparentOther]["renderQueue"] = 3500
            vrm["materialProperties"] = .objects(properties)
            extensions["VRM"] = .object(vrm)
            json["extensions"] = .object(extensions)
        }
        #expect(try VRMEntityLoader(withData: raised).shadedMaterial(withMaterialIndex: transparentOther).renderQueue == 3500)
    }

    /// Blended parts sharing one queue stay parts of the mesh's one model entity,
    /// ordered by RealityKit as Unity would order them by distance.
    @Test
    func testOneQueueKeepsTheMeshOnOneModelEntity() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        let entity = try await TestSupport.sharedLoader(.seedSan).loadEntity()
        let head = Self.headModelEntities(in: entity)
        #expect(head.count == 1)
        #expect(head.first?.components[GLTFMaterialSlotsComponent.self]?.materialIndices == [2, Self.opaqueEye, Self.blendedEye])
        #expect(!(head.first?.components.has(ModelSortGroupComponent.self) ?? true))
    }

    /// Blended parts at different queues draw from model entities of their own, sorted in
    /// queue order, while the rest of the mesh keeps its entity. Parts of different meshes
    /// keep their queue order too, as bangs blended over the face of another mesh do: the
    /// sort group is the whole model's.
    @Test
    func testDifferentQueuesSplitTheBlendedPartsIntoSortedEntities() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        // Seed-san's hair, drawn by meshes other than `head`.
        let hair = 0
        let modified = try TestSupport.modifiedSeedSanData(name: "queue-split") { json in
            var materials = json.objects("materials")
            for index in [Self.opaqueEye, hair] {
                materials[index]["alphaMode"] = "BLEND"
                var extensions = materials[index].object("extensions") ?? [:]
                var mtoon = extensions.object("VRMC_materials_mtoon") ?? [:]
                mtoon["renderQueueOffsetNumber"] = -1
                extensions["VRMC_materials_mtoon"] = .object(mtoon)
                materials[index]["extensions"] = .object(extensions)
            }
            json["materials"] = .objects(materials)
        }
        let entity = try await VRMEntityLoader(withData: modified).loadEntity()
        let head = Self.headModelEntities(in: entity)
        #expect(head.count == 3)

        func sortedPart(ofMaterial materialIndex: Int) throws -> (sort: ModelSortGroupComponent, mesh: Entity?) {
            let modelEntity = try #require(entity.modelEntitiesInHierarchy.first {
                !$0.components.has(GLTFMaterialPassComponent.self)
                    && $0.components[GLTFMaterialSlotsComponent.self]?.materialIndices == [materialIndex]
            })
            return (try #require(modelEntity.components[ModelSortGroupComponent.self]), modelEntity.parent)
        }
        let over = try sortedPart(ofMaterial: Self.blendedEye)
        let underInHead = try sortedPart(ofMaterial: Self.opaqueEye)
        #expect(underInHead.sort.group == over.sort.group, "within the head mesh")
        #expect(underInHead.sort.order < over.sort.order, "within the head mesh")
        let underInHair = try sortedPart(ofMaterial: hair)
        #expect(underInHair.mesh !== over.mesh, "the hair part is meant to be in another mesh")
        #expect(underInHair.sort.group == over.sort.group, "across meshes")
        #expect(underInHair.sort.order < over.sort.order, "across meshes")

        let rest = try #require(head.first { !$0.components.has(ModelSortGroupComponent.self) })
        #expect(rest.components[GLTFMaterialSlotsComponent.self]?.materialIndices == [2])

        // The split entities are the mesh to the runtime: skinned, morphed and
        // bound to their materials like the one they came out of.
        #expect(head.allSatisfy { $0.deformedMesh?.geometry.hasBlendShapes == true })
        #expect(head.allSatisfy { $0.components.has(GLTFSkinIndexComponent.self) })
        for modelEntity in head {
            for case let materialIndex? in modelEntity.components[GLTFMaterialSlotsComponent.self]?.materialIndices ?? [] {
                #expect(entity.materialStates[materialIndex]?.bindings.contains { $0.modelEntity === modelEntity } == true)
            }
        }
    }

    /// A blended material that writes depth is outlined from an entity of its own, sorted
    /// right after the material, and shown and hidden with the rest of the pass.
    @Test
    func testOutlineOfABlendedMaterialWritingDepthDrawsRightAfterIt() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *), TestSupport.isMToonRenderingAvailable else { return }
        let hair = 0
        let modified = try TestSupport.modifiedSeedSanData(name: "outline-after") { json in
            var materials = json.objects("materials")
            materials[hair]["alphaMode"] = "BLEND"
            var extensions = materials[hair].object("extensions") ?? [:]
            var mtoon = extensions.object("VRMC_materials_mtoon") ?? [:]
            mtoon["transparentWithZWrite"] = true
            extensions["VRMC_materials_mtoon"] = .object(mtoon)
            materials[hair]["extensions"] = .object(extensions)
            json["materials"] = .objects(materials)
        }
        let entity = try await VRMEntityLoader(withData: modified).loadEntity()
        let drawingHair = entity.modelEntitiesInHierarchy.filter {
            $0.components[GLTFMaterialSlotsComponent.self]?.materialIndices.contains(hair) == true
        }
        let outlines = drawingHair.filter { $0.components.has(GLTFMaterialPassComponent.self) }
        #expect(!outlines.isEmpty)
        for outline in outlines {
            #expect(outline.components[GLTFMaterialSlotsComponent.self]?.materialIndices == [hair])
            let material = try #require(drawingHair.first {
                $0.parent === outline.parent && !$0.components.has(GLTFMaterialPassComponent.self)
            })
            let materialSort = try #require(material.components[ModelSortGroupComponent.self])
            let outlineSort = try #require(outline.components[ModelSortGroupComponent.self])
            #expect(outlineSort.group == materialSort.group)
            #expect(outlineSort.order == materialSort.order + 1)
        }

        entity.setPassEnabled(false, named: MToonShader.outlinePassName)
        #expect(outlines.allSatisfy { !$0.isEnabled })
    }

    /// The model entities drawing Seed-san's `head` mesh, the siblings of the one
    /// drawing its blended eye, passes aside.
    @available(iOS 18.0, macOS 15.0, visionOS 2.0, *)
    private static func headModelEntities(in entity: Entity) -> [ModelEntity] {
        let modelEntities = entity.modelEntitiesInHierarchy.filter {
            !$0.components.has(GLTFMaterialPassComponent.self)
        }
        guard let mesh = modelEntities.first(where: {
            $0.components[GLTFMaterialSlotsComponent.self]?.materialIndices.contains(blendedEye) == true
        })?.parent else { return [] }
        return modelEntities.filter { $0.parent === mesh }
    }
}
#endif
