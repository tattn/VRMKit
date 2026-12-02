#if canImport(RealityKit)
import Foundation
import RealityKit
import simd
import Testing
import VRMKit
import VRMKitRuntime
import VRMTestSupport
@testable import VRMRealityKit

/// A model loaded for an app drawing it with a renderer of its own, which builds what
/// RealityKit draws with only when it falls back to RealityKit.
@Suite
@MainActor
struct OnDemandRenderResourcesTests {
    /// The load builds the node graph, the pose and a working instance, and nothing to draw.
    @Test
    func testAnOnDemandLoadBuildsNothingToDraw() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        let loader = try VRMEntityLoader(withData: TestSupport.seedSanData, renderResources: .onDemand)
        let entity = try await loader.loadEntity()
        let immediate = try await TestSupport.sharedLoader(.seedSan).loadEntity()

        #expect(!entity.hasRenderResources)
        #expect(immediate.hasRenderResources)
        #expect(entity.modelEntitiesInHierarchy.isEmpty)
        #expect(entity.deformedMeshes.isEmpty)
        #expect(entity.skinBindings.isEmpty)
        #expect(entity.morphBindings.isEmpty)
        #expect(entity.materialStates.isEmpty)
        #expect(loader.resources.textureCache.isEmpty)
        #expect(loader.resources.materials.allSatisfy { $0 == nil })
        #expect(loader.resources.meshTemplates.isEmpty)
        #expect(loader.resources.meshVertices.isEmpty)
        #expect(nodeNames(of: entity) == nodeNames(of: immediate))
        #expect(entity.instance?.asset.materials.map(\.resolvedAlphaMode)
            == immediate.instance?.asset.materials.map(\.resolvedAlphaMode))

        let instance = try #require(entity.instance)
        #expect(!instance.availableExpressions.isEmpty)
        var reader = instance.makeOutputReader(solvesSkins: true)
        _ = reader.takeChanges()
        instance.setExpressions([.preset(.aa): 1])
        #expect(reader.takeChanges().morphWeights.values.contains { $0.contains(1) })
        let head = try #require(entity.entity(for: .head))
        let headNode = try #require(instance.node(for: .head))
        entity.pose?.setLocalRotation(simd_quatf(angle: 0.3, axis: SIMD3(0, 1, 0)), ofNode: headNode)
        #expect(head.transform.rotation.vector.isApproximatelyEqual(to: simd_quatf(angle: 0.3, axis: SIMD3(0, 1, 0)).vector))
        entity.update(deltaTime: 1.0 / 60)
        #expect(!reader.takeChanges().skins.isEmpty)
        try instance.playAnimation(VRMAnimation(data: VRMASampleFixture.standard()), loops: true)
        entity.update(deltaTime: 0.5)
        #expect(instance.animationPlayer.isPlaying)
    }

    /// The material APIs have nothing to reach, and the deformation APIs nothing to deform,
    /// until the build; a copy taken meanwhile has nothing to draw and cannot build.
    @Test
    func testTheRenderingAPIsDoNothingBeforeTheBuild() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        let entity = try await VRMEntityLoader(withData: TestSupport.seedSanData, renderResources: .onDemand).loadEntity()

        #expect(entity.materialIndices(under: entity).isEmpty)
        #expect(entity.materialState(MToonAnimatableMaterialState.self, ofMaterial: 0) == nil)
        #expect(!entity.updateMaterialStates(MToonAnimatableMaterialState.self) { _ in true })
        entity.setMaterialColor(SIMD4(1, 0, 0, 1), for: .color, ofMaterial: 0)
        entity.setMToonLighting(direction: SIMD3(0, 1, 0), color: SIMD3(1, 1, 1), ambient: .zero)
        entity.waitForMaterialStateWrites()
        entity.invalidateSkinPose()
        entity.updateSkinPose()
        entity.flushDeformation()

        let copy = entity.snapshot()
        #expect(!copy.hasRenderResources)
        #expect(copy.modelEntitiesInHierarchy.isEmpty)
        await #expect(throws: VRMError.self) { try await copy.buildRenderResources() }
        #expect(!entity.clone(recursive: true).hasRenderResources)
    }

    /// The build makes what an immediate load makes, drawing the instance as it stands with
    /// what was set on the passes and materials meanwhile.
    @Test(arguments: [Fixture.seedSan, .aliciaSolidStandard])
    func testTheBuildMatchesAnImmediateLoad(fixture: Fixture) async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        let immediate = try await fixture.loader(renderResources: .immediate).loadEntity()
        let onDemand = try await fixture.loader(renderResources: .onDemand).loadEntity()
        try configure(onDemand)
        try await onDemand.buildRenderResources()
        try configure(immediate)

        #expect(onDemand.hasRenderResources)
        #expect(!onDemand.modelEntitiesInHierarchy.isEmpty)
        #expect(structure(of: onDemand) == structure(of: immediate))
        #expect(onDemand.deformedMeshes.count == immediate.deformedMeshes.count)
        #expect(onDemand.skinBindings.count == immediate.skinBindings.count)
        #expect(Set(onDemand.morphBindings.keys) == Set(immediate.morphBindings.keys))
        #expect(Set(onDemand.materialStates.keys) == Set(immediate.materialStates.keys))
        #expect(TestSupport.morphWeights(in: onDemand) == TestSupport.morphWeights(in: immediate))
        let materialTypes: [VRM1.Expressions.Expression.MaterialColorBind.MaterialColorType] = [
            .color, .emissionColor, .shadeColor, .matcapColor, .rimColor, .outlineColor,
        ]
        for (index, state) in immediate.materialStates {
            for type in materialTypes {
                let expected = state.animatable?.color(for: type)
                let built = onDemand.materialStates[index]?.animatable?.color(for: type)
                #expect(built?.isApproximatelyEqual(to: expected ?? .zero, tolerance: 0.001) ?? (expected == nil),
                        "material \(index) \(type)")
            }
        }
        for (built, expected) in zip(onDemand.modelEntitiesInHierarchy, immediate.modelEntitiesInHierarchy) {
            for (builtMaterial, expectedMaterial) in zip(built.model?.materials ?? [], expected.model?.materials ?? []) {
                let builtColor = builtMaterial.currentColor(for: .color, in: onDemand.outputColorSpace)
                let expectedColor = expectedMaterial.currentColor(for: .color, in: immediate.outputColorSpace)
                #expect(builtColor.isApproximatelyEqual(to: expectedColor, tolerance: 0.001), "\(built.name)")
            }
        }
        #expect(!onDemand.deformedMeshes.contains { $0.isDeformationPending })
        immediate.flushDeformation()
        for (built, expected) in zip(onDemand.modelEntitiesInHierarchy, immediate.modelEntitiesInHierarchy) {
            #expect(built.deformedMesh?.jointTransforms == expected.deformedMesh?.jointTransforms, "\(built.name)")
        }
    }

    /// Building again, or from several callers at once, builds once.
    @Test
    func testConcurrentAndRepeatedBuildsBuildOnce() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        let loader = try VRMEntityLoader(withData: TestSupport.seedSanData, renderResources: .onDemand)
        let entity = try await loader.loadEntity()
        let other = try await loader.loadEntity()

        async let first: Void = entity.buildRenderResources()
        async let second: Void = entity.buildRenderResources()
        async let third: Void = other.buildRenderResources()
        _ = try await (first, second, third)
        let built = structure(of: entity)
        let modelCount = entity.modelEntitiesInHierarchy.count
        try await entity.buildRenderResources()

        #expect(structure(of: entity) == built)
        #expect(entity.modelEntitiesInHierarchy.count == modelCount)
        #expect(entity.deformedMeshes.count == modelCount)
        #expect(structure(of: other) == built)
        let immediate = try await TestSupport.sharedLoader(.seedSan).loadEntity()
        #expect(built == structure(of: immediate))
    }

    /// A build that fails leaves the entity without render resources, to build again.
    @Test
    func testAFailedBuildCanBeTriedAgain() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        let shader = FailingOnceShader()
        let entity = try await GLTFEntityLoader(withURL: GLTFSampleAsset.simpleTexture.url, shaders: [shader],
                                                renderResources: .onDemand).loadEntity()

        await #expect(throws: FailingOnceShader.Failure.self) { try await entity.buildRenderResources() }
        #expect(!entity.hasRenderResources)
        #expect(entity.modelEntitiesInHierarchy.isEmpty)
        #expect(entity.deformedMeshes.isEmpty)
        #expect(entity.materialStates.isEmpty)

        try await entity.buildRenderResources()
        let immediate = try await GLTFEntityLoader(withURL: GLTFSampleAsset.simpleTexture.url, shaders: []).loadEntity()
        #expect(entity.hasRenderResources)
        #expect(structure(of: entity) == structure(of: immediate))
        #expect(entity.deformedMeshes.count == immediate.deformedMeshes.count)
    }

    /// An accessory, a glTF entity attached under the model, builds its own render resources,
    /// and takes a pass set for every slot of the model it hangs under before either built.
    @Test
    func testAnAccessoryBuildsItsOwn() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *), TestSupport.isMToonRenderingAvailable else { return }
        let shaders = { [MToonShader(source: .convertAll(MToonConversionStyle(outlineWidthFactor: 0.002)))] }
        let model = try await VRMEntityLoader(withData: TestSupport.seedSanData, renderResources: .onDemand).loadEntity()
        let accessory = try await GLTFEntityLoader(withURL: GLTFSampleAsset.simpleTexture.url, shaders: shaders(),
                                                   renderResources: .onDemand).loadEntity()
        let immediate = try await GLTFEntityLoader(withURL: GLTFSampleAsset.simpleTexture.url, shaders: shaders()).loadEntity()
        try #require(model.entity(for: .head)).addChild(accessory)
        #expect(accessory.modelEntitiesInHierarchy.isEmpty)

        model.setPassEnabled(false, named: MToonShader.outlinePassName)
        try await model.buildRenderResources()
        #expect(!accessory.hasRenderResources)
        #expect(accessory.modelEntitiesInHierarchy.isEmpty)
        #expect(outlines(of: model).allSatisfy { !$0.isEnabled })

        try await accessory.buildRenderResources()
        immediate.setPassEnabled(false, named: MToonShader.outlinePassName)
        #expect(!outlines(of: accessory).isEmpty)
        #expect(structure(of: accessory) == structure(of: immediate))
        #expect(accessory.materialIndices(under: accessory) == immediate.materialIndices(under: immediate))
        #expect(accessory.mtoonParameters(forMaterialIndex: 0)?.baseColor
            == immediate.mtoonParameters(forMaterialIndex: 0)?.baseColor)
    }

    /// A glTF animation plays on the instance before the build, and the build draws where it stands.
    @Test
    func testAGLTFAnimationPlaysBeforeTheBuild() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        let entity = try await GLTFEntityLoader(withURL: GLTFSampleAsset.animatedMorphCube.url,
                                                renderResources: .onDemand).loadEntity()
        let instance = try #require(entity.instance)
        try entity.playAnimation(at: 0, loops: true)
        entity.updateAnimations(deltaTime: 0.5)
        let node = try #require(instance.asset.meshIndicesByNode.keys.first)
        let weights = try #require(instance.morphWeights(ofNode: node))
        #expect(weights.contains { $0 != 0 })

        try await entity.buildRenderResources()
        #expect(entity.morphBindings[node]?.modelEntities.first?.deformedMesh?.blendShapeWeights == weights)
    }

    // MARK: - Fixtures

    /// Fails the first material it is asked for, and leaves every other one to the built-in path.
    @available(iOS 18.0, macOS 15.0, visionOS 2.0, *)
    final class FailingOnceShader: GLTFMaterialShader {
        struct Failure: Error {}

        private var hasFailed = false

        func makeMaterial(for context: GLTFMaterialShaderContext) throws -> GLTFShadedMaterial? {
            guard hasFailed else {
                hasFailed = true
                throw Failure()
            }
            return nil
        }
    }

    enum Fixture: CustomTestStringConvertible, Sendable {
        /// MToon with outlines, and an expression coloring material 0.
        case seedSan
        /// VRM 0.x through the built-in Unlit / PBR path.
        case aliciaSolidStandard

        var testDescription: String {
            switch self {
            case .seedSan: "Seed-san"
            case .aliciaSolidStandard: "AliciaSolid, standard materials"
            }
        }

        @available(iOS 18.0, macOS 15.0, visionOS 2.0, *)
        @MainActor
        func loader(renderResources: GLTFRenderResources) throws -> VRMEntityLoader {
            switch self {
            case .seedSan:
                let data = try TestSupport.modifiedSeedSanExpressions(name: "colored happy") { preset in
                    guard var happy = preset.object("happy") else {
                        throw VRMError.dataInconsistent("Missing Seed-san expression fixture data")
                    }
                    happy["materialColorBinds"] = [["material": 0, "type": "color", "targetValue": [0.8, 0.4, 1.0, 1.0]]]
                    preset["happy"] = .object(happy)
                }
                return try VRMEntityLoader(withData: data, renderResources: renderResources)
            case .aliciaSolidStandard:
                return try VRMEntityLoader(withData: TestSupport.aliciaSolidData, shaders: [], renderResources: renderResources)
            }
        }
    }

    /// Sets what an app may set before building: expressions, the first-person view, passes
    /// and hidden materials.
    @available(iOS 18.0, macOS 15.0, visionOS 2.0, *)
    private func configure(_ entity: VRMEntity) throws {
        let instance = try #require(entity.instance)
        instance.setExpressions([.preset(.happy): 1, .preset(.aa): 0.5])
        instance.firstPersonRenderMode = .firstPerson
        entity.setPassEnabled(false, named: MToonShader.outlinePassName)
        entity.setPassEnabled(true, named: MToonShader.outlinePassName, forMaterials: [1])
        entity.setMaterialsHidden(true, forMaterials: [2])
    }

    // MARK: - Reading the entity graph

    /// Every entity in child order, with what it draws and how.
    @available(iOS 18.0, macOS 15.0, visionOS 2.0, *)
    private func structure(of root: Entity) -> [String] {
        var lines: [String] = []
        func visit(_ entity: Entity, depth: Int) {
            var line = "\(String(repeating: " ", count: depth))\(entity.name) enabled=\(entity.isEnabled)"
            if let model = entity as? ModelEntity {
                let merged = model.mergedMesh
                line += """
                     materials=\(model.components[GLTFMaterialSlotsComponent.self]?.materialIndices ?? []) \
                    count=\(model.model?.materials.count ?? -1) \
                    pass=\(model.components[GLTFMaterialPassComponent.self]?.name ?? "-") \
                    skin=\(model.components[GLTFSkinIndexComponent.self].map { "\($0.skinIndex)" } ?? "-") \
                    queue=\(model.components[ModelSortGroupComponent.self].map { "\($0.order)" } ?? "-") \
                    visible=\(merged?.visibleSlots ?? []) hidden=\(merged?.hiddenSlots.sorted() ?? []) \
                    firstPerson=\(merged?.isFirstPerson ?? false) \
                    parts=\(model.deformedMesh?.lowLevelMesh.parts.map(\.materialIndex) ?? [])
                    """
            }
            lines.append(line)
            for child in entity.children {
                visit(child, depth: depth + 1)
            }
        }
        visit(root, depth: 0)
        return lines
    }

    @available(iOS 18.0, macOS 15.0, visionOS 2.0, *)
    private func nodeNames(of entity: GLTFEntity) -> [String?] {
        entity.gltf.nodes.indices.map { entity.entity(forNodeAt: $0)?.name }
    }

    @available(iOS 18.0, macOS 15.0, visionOS 2.0, *)
    private func outlines(of root: Entity) -> [ModelEntity] {
        root.modelEntitiesInHierarchy.filter {
            $0.components[GLTFMaterialPassComponent.self]?.name == MToonShader.outlinePassName
        }
    }
}

#endif
