#if canImport(RealityKit)
import CoreGraphics
import Foundation
import RealityKit
import Metal
import VRMKit
import VRMKitRuntime

/// Builds one scene of a glTF document into one RealityKit entity graph.
///
/// A builder lives for one load; what the document resolves to lives in ``GLTFResourceCache``.
@available(iOS 18.0, macOS 15.0, visionOS 2.0, *)
@MainActor
final class GLTFSceneBuilder {
    let resources: GLTFResourceCache
    /// Made by the loader, so a VRM load builds into a ``VRMEntity``.
    let root: GLTFEntity
    /// Whether the build makes what RealityKit draws with, rather than noting each mesh in
    /// ``deferredMeshes`` (``GLTFRenderResources/onDemand``).
    let buildsRenderResources: Bool
    var sceneIndex: Int { root.sceneIndex }
    var document: GLTFDocument { resources.document }
    var gltf: GLTF { resources.gltf }

    var prepared = GLTFPreparedResources()

    /// Where one load's time goes, which the loader logs.
    struct Timings {
        /// The prepare pass: vertex decoding and its derived data, off the actor.
        var prepareGeometry: Duration = .zero
        /// The prepare pass: image decoding and the texture uploads, off the actor.
        var prepareTextures: Duration = .zero
        /// The part of ``prepareTextures`` RealityKit spends making texture resources.
        var textureUploads: Duration = .zero
        /// Deciding which MASK materials discard nothing, off the actor once both passes are done.
        var cutoutCoverage: Duration = .zero
        /// Textures the build had to make on the actor, for a material asking for one the
        /// prepare pass did not foresee.
        var textureResources: Duration = .zero
        var textureResourceCount = 0
        /// Shading only: the textures a material makes on the way are counted above.
        var materials: Duration = .zero
        var materialCount = 0
        var meshResources: Duration = .zero
        var meshResourceCount = 0
    }
    private(set) var timings = Timings()

    /// The scene's entities, by glTF node index.
    private(set) var nodes: [Entity?]

    /// One mesh entity of the scene, and the node that draws it: VRM annotates first
    /// person per node, and glTF lets two nodes draw one mesh.
    struct SceneMesh {
        let nodeIndex: Int
        let entity: Entity
    }

    /// glTF mesh index → the entities of this scene built from it, one per node.
    private var sceneMeshes: [Int: [SceneMesh]] = [:]
    /// Skin index → this scene's joints in the order RealityKit's skeleton uses.
    private var jointEntitiesBySkin: [Int: [Entity]] = [:]
    /// What the built-in path makes of a material, while the shader chain decorates it.
    private var standardMaterialCache: [Int: Material] = [:]
    /// The sort group the blended parts of the whole model draw in, by render queue.
    private let renderQueueSortGroup = ModelSortGroup()
    private var cachedModelKeepsQueueOrder: Bool?

    /// One mesh a node draws, which a build making no render resources leaves for later.
    struct DeferredMesh {
        let nodeIndex: Int
        let meshIndex: Int
        let skinIndex: Int?
    }

    /// The meshes the scene draws, in the order a build making them would make them.
    private(set) var deferredMeshes: [DeferredMesh] = []

    /// Reuses the root's node entities when its load already built them.
    init(resources: GLTFResourceCache, root: GLTFEntity, buildsRenderResources: Bool = true) {
        self.resources = resources
        self.root = root
        self.buildsRenderResources = buildsRenderResources
        self.nodes = root.nodeEntities ?? Array(repeating: nil, count: resources.gltf.nodes.count)
    }

    struct BuiltScene {
        let meshes: [Int: [SceneMesh]]
    }

    /// Checks the required extensions, the node graph, the skins and the scene's roots,
    /// before any vertex is read.
    func validateDocument() throws {
        try validateRequiredExtensions()
        let scene = try gltf.load(\.scenes, at: sceneIndex)
        try resources.nodeHierarchy().validateSceneRoots(scene.nodes ?? [], sceneIndex: sceneIndex)
    }

    /// Conditions the vertex data and the images the build draws with, off the actor the
    /// entity graph is built on.
    func prepare() async throws {
        // Vertex decoding is CPU-bound and the texture uploads wait on the GPU, so the
        // two passes overlap rather than queue.
        async let geometry: Void = prepareGeometryPass()
        async let textures: Void = prepareTexturePass()
        _ = try await (geometry, textures)
        try Task.checkCancellation()
        // Reads the decoded geometry against the decoded images, so it follows both.
        let coverageStarted = ContinuousClock.now
        try await prepareCutoutCoverage()
        timings.cutoutCoverage = ContinuousClock.now - coverageStarted
    }

    private func prepareGeometryPass() async throws {
        let started = ContinuousClock.now
        try await prepareGeometry()
        timings.prepareGeometry = ContinuousClock.now - started
    }

    private func prepareTexturePass() async throws {
        guard buildsRenderResources else { return }
        let started = ContinuousClock.now
        try await prepareTextures()
        let uploadsStarted = ContinuousClock.now
        try await makeTextureResources()
        timings.textureUploads = ContinuousClock.now - uploadsStarted
        timings.prepareTextures = ContinuousClock.now - started
    }

    func build() throws -> BuiltScene {
        let gltfScene = try gltf.load(\.scenes, at: sceneIndex)
        for node in gltfScene.nodes ?? [] {
            root.addChild(try self.node(withNodeIndex: node))
        }
        root.setNodeEntities(nodes)
        return BuiltScene(meshes: sceneMeshes)
    }

    /// The prepare pass of ``build(_:)``: the vertex layouts and the textures, off the actor
    /// the entity graph is built on.
    func prepareRenderResources() async throws {
        async let vertices: Void = prepareVertexPass()
        async let textures: Void = prepareTexturePass()
        _ = try await (vertices, textures)
    }

    private func prepareVertexPass() async throws {
        let started = ContinuousClock.now
        try await layOutVertices()
        timings.prepareGeometry = ContinuousClock.now - started
    }

    /// Builds the meshes a load making no render resources deferred, under the node entities
    /// it built, as a load making them would have.
    func build(_ meshes: [DeferredMesh]) throws -> BuiltScene {
        var built: [(node: Entity, mesh: Entity)] = []
        for item in meshes {
            guard let node = nodes[safe: item.nodeIndex] ?? nil else {
                throw VRMError._dataInconsistent("node \(item.nodeIndex) draws a mesh but has no entity")
            }
            let meshEntity = try mesh(withMeshIndex: item.meshIndex, skinIndex: item.skinIndex, nodeIndex: item.nodeIndex)
            root.registerMorphBindings(forNodeAt: item.nodeIndex, modelEntities: meshEntity.modelEntitiesInHierarchy)
            built.append((node, meshEntity))
        }
        // Attached once every mesh is built, so a build that fails leaves the graph as it
        // was. A load puts a node's mesh before its children.
        for (node, meshEntity) in built {
            node.children.insert(meshEntity, beforeIndex: 0)
        }
        return BuiltScene(meshes: sceneMeshes)
    }

    /// Fails the load when the file requires an extension this renderer does not
    /// implement, or leans on one past what is implemented of it.
    private func validateRequiredExtensions() throws {
        try resources.reader().validateRequiredExtensions(supported: resources.supportedRequiredExtensions,
                                                          readsMToon: false)
    }

    func node(withNodeIndex index: Int) throws -> Entity {
        if let cache = try loadCached(nodes, at: index, of: "node") { return cache }

        let entity = Entity()
        // A skinned mesh may sit below one of its own joints, so publish the entity before
        // its subtree exists to end that recursion.
        nodes[index] = entity
        do {
            try build(entity, forNodeAt: index)
        } catch {
            nodes[index] = nil
            throw error
        }
        return entity
    }

    private func build(_ entity: Entity, forNodeAt index: Int) throws {
        let gltfNode = try gltf.load(\.nodes, at: index)
        entity.name = gltfNode.name ?? "node_\(index)"
        entity.components.set(GLTFNodeComponent(nodeIndex: index))
        entity.transform = gltfNode.localTransform

        if let cameraIndex = gltfNode.camera {
            try applyCamera(withCameraIndex: cameraIndex, to: entity)
        }

        if let meshIndex = gltfNode.mesh {
            if buildsRenderResources {
                let meshEntity = try mesh(withMeshIndex: meshIndex, skinIndex: gltfNode.skin, nodeIndex: index)
                entity.addChild(meshEntity)
                root.registerMorphBindings(forNodeAt: index, modelEntities: meshEntity.modelEntitiesInHierarchy)
            } else {
                try deferMesh(withMeshIndex: meshIndex, skinIndex: gltfNode.skin, nodeIndex: index)
            }
        }

        for child in gltfNode.children ?? [] {
            entity.addChild(try node(withNodeIndex: child))
        }
    }

    private func applyCamera(withCameraIndex index: Int, to entity: Entity) throws {
        let gltfCamera = try gltf.load(\.cameras, at: index)
        switch gltfCamera.type {
        case .perspective:
            let perspective = try gltfCamera.perspective ??? .keyNotFound("perspective")
            let fovDegrees: Float
            let fovOrientation: CameraFieldOfViewOrientation
            if let aspectRatio = perspective.aspectRatio, aspectRatio > 0 {
                let yFov = perspective.yfov
                let xFov = 2 * atan(tan(yFov * 0.5) * aspectRatio)
                fovDegrees = xFov * 180 / .pi
                fovOrientation = .horizontal
            } else {
                fovDegrees = perspective.yfov * 180 / .pi
                fovOrientation = .vertical
            }
            var component = PerspectiveCameraComponent(near: perspective.znear,
                                                       far: perspective.zfar ?? .infinity,
                                                       fieldOfViewInDegrees: fovDegrees)
            component.fieldOfViewOrientation = fovOrientation
            entity.components.set(component)
        case .orthographic:
            let orthographic = try gltfCamera.orthographic ??? .keyNotFound("orthographic")
            var component = OrthographicCameraComponent()
            component.near = orthographic.znear
            component.far = orthographic.zfar
            component.scale = orthographic.ymag
            component.scaleDirection = .vertical
            entity.components.set(component)
        }
    }

    /// The entity one node renders a glTF mesh through, one per call.
    func mesh(withMeshIndex index: Int, skinIndex: Int?, nodeIndex: Int) throws -> Entity {
        let key = try resources.reader().meshKey(forNodeAt: nodeIndex, meshIndex: index, skinIndex: skinIndex)
        // Built once per template and cloned per node: the clones share the vertex data
        // and each deform a mesh of their own with their own pose and weights.
        let meshEntity = try meshTemplate(key, nodeIndex: nodeIndex).clone(recursive: true)
        try instantiateDeformedMeshes(in: meshEntity)
        try registerSkinBindings(in: meshEntity)
        registerMaterialBindings(in: meshEntity)
        sceneMeshes[index, default: []].append(.init(nodeIndex: nodeIndex, entity: meshEntity))
        return meshEntity
    }

    /// Notes a mesh for ``build(_:)``, building the joints a load making the mesh binds it
    /// to, so the scene has the same node entities either way: a joint the scene does not
    /// reach is built for its skin alone.
    private func deferMesh(withMeshIndex index: Int, skinIndex: Int?, nodeIndex: Int) throws {
        deferredMeshes.append(DeferredMesh(nodeIndex: nodeIndex, meshIndex: index, skinIndex: skinIndex))
        let key = try resources.reader().meshKey(forNodeAt: nodeIndex, meshIndex: index, skinIndex: skinIndex)
        let mesh = try assetMesh(key, nodeIndex: nodeIndex).mesh
        guard let skinIndex = mesh.skinIndex, mesh.geometry.isSkinned, !mesh.materialIndices.isEmpty else { return }
        for joint in try loadCached(resources.reader().skins, at: skinIndex, of: "skin").joints {
            _ = try node(withNodeIndex: joint)
        }
    }

    /// The clone source for one mesh as one node draws it, which never joins a scene.
    private func meshTemplate(_ key: GLTFAssetReader.MeshKey, nodeIndex: Int) throws -> Entity {
        if let cache = resources.meshTemplates[key] { return cache }
        let template = try makeMeshEntity(key, nodeIndex: nodeIndex)
        resources.meshTemplates[key] = template
        return template
    }

    private func makeMeshEntity(_ key: GLTFAssetReader.MeshKey, nodeIndex: Int) throws -> Entity {
        let built = try assetMesh(key, nodeIndex: nodeIndex)
        for warning in built.warnings {
            resources.logOnce(warning.key, warning.message)
        }
        let mesh = built.mesh
        let meshEntity = Entity()
        meshEntity.name = mesh.name
        guard !mesh.materialIndices.isEmpty else { return meshEntity }

        let primitives = try mesh.materialIndices.map { materialIndex in
            SlotMaterial(materialIndex: materialIndex,
                         shaded: try materialIndex.map { try shadedMaterial(withMaterialIndex: $0) }
                             ?? GLTFShadedMaterial(material: Self.defaultMaterial()))
        }
        let skeleton = try mesh.skinIndex.map { try self.skeleton(withSkinIndex: $0) }
        // One vertex array for the whole mesh: every entity drawing it, render passes
        // and render-queue groups alike, deforms from the same source and draws its own
        // slots of it, so the vertices are skinned once per frame, not once per entity.
        let started = ContinuousClock.now
        let source = try GLTFMeshSource(geometry: mesh.geometry, vertices: resources.meshVertices.removeValue(forKey: key),
                                        skeleton: skeleton, context: try GLTFDeformationContext.shared())
        timings.meshResources += ContinuousClock.now - started
        timings.meshResourceCount += 1
        let skinIndex = mesh.skinIndex

        // Each distinct pass of the mesh's materials becomes one sibling model entity
        // drawing every slot whose material has the pass, in first-appearance order. The ones
        // drawn after a blended material get an entity per render queue instead.
        var passNames: [String] = []
        for primitive in primitives {
            for pass in primitive.shaded.additionalPasses where !passNames.contains(pass.name) {
                passNames.append(pass.name)
            }
        }
        for name in passNames {
            let drawn = primitives.enumerated().compactMap { slot, primitive in
                primitive.shaded.additionalPasses.first { $0.name == name }.map {
                    (slot: slot, pass: $0, queue: $0.drawsAfterMaterial ? primitive.shaded.renderQueue : nil)
                }
            }
            for (queue, drawn) in Self.groupedByQueue(drawn, queue: \.queue) {
                let passEntity = makeModelEntity(name: Self.entityName("\(meshEntity.name)_\(name)", queue: queue),
                                                 source: source,
                                                 primitives: primitives,
                                                 drawing: drawn.map {
                                                     SlotDrawing(slot: $0.slot, material: $0.pass.material,
                                                                 isInitiallyVisible: $0.pass.isInitiallyEnabled)
                                                 },
                                                 skinIndex: skinIndex)
                passEntity.components.set(GLTFMaterialPassComponent(name: name))
                if let queue { sort(passEntity, inQueue: queue, afterMaterials: true) }
                grantBoundsBudget(to: passEntity, passes: drawn.map(\.pass))
                // The passes go on before the main model entity, keeping their draw order.
                meshEntity.addChild(passEntity)
            }
        }

        // RealityKit sorts blended parts back to front by their bounds, which flips parts an
        // author stacked on purpose, such as an eye highlight over its iris, once the view
        // tilts. When the materials ask for a draw order, the parts draw from one entity per
        // queue in a model-wide sort group that keeps it.
        let keepsQueueOrder = try modelKeepsQueueOrder()
        for (queue, slots) in Self.groupedByQueue(Array(primitives.indices), queue: {
            keepsQueueOrder ? primitives[$0].shaded.renderQueue : nil
        }) {
            let modelEntity = makeModelEntity(
                name: Self.entityName("\(meshEntity.name)_model", queue: queue),
                source: source,
                primitives: primitives,
                drawing: slots.map {
                    SlotDrawing(slot: $0, material: primitives[$0].shaded.material, isInitiallyVisible: true)
                },
                skinIndex: skinIndex)
            if let queue { sort(modelEntity, inQueue: queue, afterMaterials: false) }
            meshEntity.addChild(modelEntity)
        }
        return meshEntity
    }

    /// `elements` split by render queue, the lowest first and the ones without a queue last.
    private static func groupedByQueue<Element>(_ elements: [Element],
                                                queue: (Element) -> Int?) -> [(queue: Int?, elements: [Element])] {
        Dictionary(grouping: elements, by: queue)
            .sorted { ($0.key ?? .max) < ($1.key ?? .max) }
            .map { (queue: $0.key, elements: $0.value) }
    }

    private static func entityName(_ name: String, queue: Int?) -> String {
        queue.map { "\(name)_\($0)" } ?? name
    }

    /// Draws `modelEntity` at the place of `queue` among the blended parts of the whole model.
    private func sort(_ modelEntity: ModelEntity, inQueue queue: Int, afterMaterials: Bool) {
        // Every queue takes two places, its materials and the passes drawn after them.
        let order = Int32(queue * 2 + (afterMaterials ? 1 : 0))
        modelEntity.components.set(ModelSortGroupComponent(group: renderQueueSortGroup, order: order))
    }

    private struct SlotMaterial {
        let materialIndex: Int?
        let shaded: GLTFShadedMaterial
    }

    private struct SlotDrawing {
        let slot: Int
        let material: Material
        let isInitiallyVisible: Bool
    }

    /// One model entity of a template, for its clones to draw the slots of `source` that
    /// `drawing` names, each addressing its material by its position in `drawing`.
    private func makeModelEntity(name: String,
                                 source: GLTFMeshSource,
                                 primitives: [SlotMaterial],
                                 drawing: [SlotDrawing],
                                 skinIndex: Int?) -> ModelEntity {
        let entity = ModelEntity()
        entity.name = name
        var template = GLTFMeshTemplateComponent(source: source,
                                                 drawnSlots: drawing.map(\.slot),
                                                 materials: drawing.map(\.material))
        entity.components.set(GLTFMaterialSlotsComponent(materialIndices: drawing.map { primitives[$0.slot].materialIndex }))
        if let skinIndex, source.skin != nil {
            // The binding is registered per clone, once its joints exist.
            entity.components.set(GLTFSkinIndexComponent(skinIndex: skinIndex))
            // The parts carry the rest bounds, and a posed joint can carry its vertices
            // outside them; the mesh's own radius covers a pose of the body.
            template.boundsMargin = source.geometry.bounds.boundingRadius
        }
        // The component ships with the OS 27 SDKs, which bring Swift 6.4; older SDKs have no occlusion culling.
        #if compiler(>=6.4)
        if source.isDeformable, #available(iOS 27.0, macOS 27.0, visionOS 27.0, *) {
            // RealityKit only sees the rest bounds of vertices deformed here on the GPU, so its
            // occlusion culling drops a posed mesh whole, such as a turned face judged to be
            // behind its own hair, even with the bounds margin.
            entity.components.set(OcclusionCullingComponent(isEnabled: false))
        }
        #endif
        entity.components.set(GLTFMergedMeshComponent(initiallyVisibleSlots: drawing.map(\.isInitiallyVisible)))
        entity.components.set(template)
        return entity
    }

    /// Gives every model entity cloned off a template a deformed mesh of its own, drawn
    /// from the template's vertex data, so each node and each load poses its own.
    private func instantiateDeformedMeshes(in meshRoot: Entity) throws {
        for modelEntity in meshRoot.modelEntitiesInHierarchy {
            guard let template = modelEntity.components[GLTFMeshTemplateComponent.self] else { continue }
            modelEntity.components.remove(GLTFMeshTemplateComponent.self)
            let own = try GLTFDeformedMesh(source: template.source, drawnSlots: template.drawnSlots)
            var model = ModelComponent(mesh: own.meshResource, materials: template.materials)
            model.boundsMargin = template.boundsMargin
            modelEntity.setModel(model, drawing: own)
            root.registerDeformedMesh(own)
        }
    }

    /// Widens the bounding box RealityKit culls `passEntity` by, so a geometry modifier
    /// pushing vertices outward is not culled while on screen, and tells each slot's
    /// modifier how much room it got.
    private func grantBoundsBudget(to passEntity: ModelEntity,
                                   passes: [GLTFShadedMaterial.Pass]) {
        guard passes.contains(where: { $0.applyBoundsBudget != nil }),
              var template = passEntity.components[GLTFMeshTemplateComponent.self] else { return }
        // The budget covers the whole merged mesh, hidden slots included, so a slot
        // shown later still fits it.
        let budget = template.source.geometry.bounds.boundingRadius
        template.boundsMargin = max(template.boundsMargin, budget)
        for (slot, pass) in passes.enumerated() {
            guard let applyBudget = pass.applyBoundsBudget,
                  template.materials.indices.contains(slot) else { continue }
            template.materials[slot] = applyBudget(template.materials[slot], budget)
        }
        passEntity.components.set(template)
    }

    /// The UV set the meshes drawing the material at `index` carry. A shader sampling any
    /// other set renders through this one.
    func selectedTexCoord(withMaterialIndex index: Int) -> Int {
        guard let material = try? gltf.load(\.materials, at: index) else { return 0 }
        return GLTFAssetReader.resolvedTexCoord(of: material).selected
    }

    /// The main material of ``shadedMaterial(withMaterialIndex:)``.
    func material(withMaterialIndex index: Int) throws -> Material {
        try shadedMaterial(withMaterialIndex: index).material
    }

    /// The single place what a material renders as is decided.
    func shadedMaterial(withMaterialIndex index: Int) throws -> GLTFShadedMaterial {
        if let cached = try loadCached(resources.materials, at: index, of: "material") { return cached }
        defer { standardMaterialCache.removeValue(forKey: index) }
        // Resolving is not shading: an index the document does not hold fails the load
        // rather than reaching a fallback.
        let context = try makeMaterialShaderContext(withMaterialIndex: index)
        let started = ContinuousClock.now
        let texturesBefore = timings.textureResources
        let shaded: GLTFShadedMaterial
        do {
            shaded = try shadeMaterial(for: context)
        } catch {
            guard let fallback = resources.materialFallback?(context, error) else { throw error }
            shaded = fallback
        }
        timings.materials += (ContinuousClock.now - started) - (timings.textureResources - texturesBefore)
        timings.materialCount += 1
        if resources.materials.indices.contains(index) {
            resources.materials[index] = shaded
        }
        return shaded
    }

    /// What the shader chain makes of an already resolved material, falling back to the
    /// built-in Unlit / PBR path when no shader claims it.
    private func shadeMaterial(for context: GLTFMaterialShaderContext) throws -> GLTFShadedMaterial {
        for shader in resources.shaders {
            if let shaded = try shader.makeMaterial(for: context) { return shaded }
        }
        return GLTFShadedMaterial(material: try standardMaterial(for: context),
                                  renderQueue: try context.resolvedRenderQueue())
    }

    func makeMaterialShaderContext(withMaterialIndex index: Int) throws -> GLTFMaterialShaderContext {
        let (gltfMaterial, materialProperty) = try materialSource(withMaterialIndex: index)
        return GLTFMaterialShaderContext(builder: self,
                                         materialIndex: index,
                                         material: gltfMaterial,
                                         vrm0MaterialProperty: materialProperty)
    }

    /// The built-in Unlit / PBR path of the glTF core specification, rendering every
    /// material the shader chain leaves unclaimed. Shaders reach it through
    /// ``GLTFMaterialShaderContext/standardMaterial()`` to decorate its result.
    func standardMaterial(for context: GLTFMaterialShaderContext) throws -> Material {
        if let cached = standardMaterialCache[context.materialIndex] { return cached }
        let material = try makeStandardMaterial(for: context)
        standardMaterialCache[context.materialIndex] = material
        return material
    }

    private func makeStandardMaterial(for context: GLTFMaterialShaderContext) throws -> Material {
        let index = context.materialIndex
        let gltfMaterial = context.material
        let useUnlit = try drawsUnlit(withMaterialIndex: index)
        let resolvedAlphaMode = context.resolvedAlphaMode
        let tint = gltfMaterial.pbrMetallicRoughness
            .map { resources.outputColorSpace.color($0.baseColorFactor) } ?? .white

        if useUnlit {
            // RealityKit's tone mapping visibly darkens flat art, so opt out of it where it applies.
            var material = UnlitMaterial(applyPostProcessToneMap: !resources.compensatesToneMapping)
            if let pbr = gltfMaterial.pbrMetallicRoughness,
               let baseTexture = pbr.baseColorTexture {
                let textureParam = try materialTexture(withTextureIndex: baseTexture.index, semantic: .color)
                material.color = .init(tint: tint, texture: textureParam)
            } else {
                material.color = .init(tint: tint)
            }
            applyAlphaMode(resolvedAlphaMode, alphaCutoff: gltfMaterial.alphaCutoff, to: &material)
            if gltfMaterial.doubleSided {
                material.faceCulling = .none
            }
            material.textureCoordinateTransform = standardTextureTransform(withMaterialIndex: index, of: gltfMaterial)
            return material
        }

        var material = PhysicallyBasedMaterial()
        if let pbr = gltfMaterial.pbrMetallicRoughness {
            if let baseTexture = pbr.baseColorTexture {
                let textureParam = try materialTexture(withTextureIndex: baseTexture.index, semantic: .color)
                material.baseColor = .init(tint: tint, texture: textureParam)
            } else {
                material.baseColor = .init(tint: tint)
            }

            if let metallicTexture = pbr.metallicRoughnessTexture {
                // glTF multiplies the sampled channel by its factor, as RealityKit's
                // texture-plus-scale pair does.
                let textures = try metallicRoughnessTextures(withTextureIndex: metallicTexture.index)
                material.metallic = .init(scale: pbr.metallicFactor, texture: textures.metal)
                material.roughness = .init(scale: pbr.roughnessFactor, texture: textures.rough)
            } else {
                material.metallic = .init(floatLiteral: pbr.metallicFactor)
                material.roughness = .init(floatLiteral: pbr.roughnessFactor)
            }
        } else {
            material.baseColor = .init(tint: tint)
            material.metallic = .init(floatLiteral: 1.0)
            material.roughness = .init(floatLiteral: 1.0)
        }

        if let normalTexture = gltfMaterial.normalTexture {
            material.normal.texture = try normalTextureParameter(normalTexture)
        }

        if let occlusionTexture = gltfMaterial.occlusionTexture {
            material.ambientOcclusion.texture = try occlusionTextureParameter(occlusionTexture)
        }

        try applyEmission(of: gltfMaterial, to: &material)

        applyAlphaMode(resolvedAlphaMode, alphaCutoff: gltfMaterial.alphaCutoff, to: &material)
        if gltfMaterial.doubleSided {
            material.faceCulling = .none
        }
        material.textureCoordinateTransform = standardTextureTransform(withMaterialIndex: index, of: gltfMaterial)

        return material
    }

    /// glTF emits ``GLTF/Material/emission`` times `emissiveTexture`. RealityKit shows the brighter
    /// of the emissive color and texture instead of their product, so with a texture the
    /// factor's brightest channel goes into `emissiveIntensity`, which scales the texture,
    /// and its hue is baked into the texture.
    private func applyEmission(of gltfMaterial: GLTF.Material, to material: inout PhysicallyBasedMaterial) throws {
        let factor = gltfMaterial.emission
        guard let texture = gltfMaterial.emissiveTexture else {
            if factor != .zero {
                material.setUntexturedEmission(factor, in: resources.outputColorSpace)
            }
            return
        }
        let (intensity, tint) = Self.emissiveIntensityAndTint(of: factor)
        let parameter = tint == .one
            ? try materialTexture(withTextureIndex: texture.index, semantic: .color)
            : try bakedTexture(withTextureIndex: texture.index, bake: .emissiveTint(tint))
        material.emissiveColor = .init(texture: parameter)
        material.emissiveIntensity = intensity
    }

    /// `factor` split into its brightest channel and the hue left when that channel is 1.
    /// A black factor keeps the texture as it is, at no intensity.
    nonisolated static func emissiveIntensityAndTint(of factor: SIMD3<Float>) -> (intensity: Float, tint: SIMD3<Float>) {
        let intensity = factor.max()
        return intensity > 0 ? (intensity, factor / intensity) : (0, .one)
    }

    /// The `KHR_texture_transform` a material renders with. RealityKit gives a material
    /// one UV transform, so the first UV-accessed texture's wins.
    func selectedUVTransform(withMaterialIndex index: Int,
                             textures: [GLTFSampledTexture]) -> GLTFUVTransform {
        let selected = textures.first?.transform ?? GLTFUVTransform()
        if textures.contains(where: { ($0.transform ?? GLTFUVTransform()) != selected }) {
            resources.logOnce("uvTransform-\(index)", """
                Material \(index) has per-texture KHR_texture_transform values; \
                RealityKit applies the first UV-accessed transform to all of its textures.
                """)
        }
        return selected
    }

    /// Converts `KHR_texture_transform` into RealityKit's `textureCoordinateTransform`.
    /// Only the rotation direction mirrors: offset and scale already act from the corner
    /// the extension measures from.
    private func standardTextureTransform(withMaterialIndex index: Int,
                                          of gltfMaterial: GLTF.Material) -> MaterialParameterTypes.TextureCoordinateTransform {
        let transform = selectedUVTransform(withMaterialIndex: index,
                                            textures: GLTFAssetReader.sampledTextures(of: gltfMaterial))
        return MaterialParameterTypes.TextureCoordinateTransform(offset: transform.offset,
                                                                 scale: transform.scale,
                                                                 rotation: -transform.rotation)
    }

    /// What MToon data the material at `index` carries, from the `VRMC_materials_mtoon`
    /// extension or the VRM 0.x material property. The built-in fallback and tangent
    /// generation both read it.
    func mtoonResolution(withMaterialIndex index: Int) throws -> MToonMaterialDescriptor.Resolution {
        if let cached = resources.mtoonResolutionCache[index] {
            return cached
        }
        let (gltfMaterial, materialProperty) = try materialSource(withMaterialIndex: index)
        let resolution = MToonMaterialDescriptor.resolve(material: gltfMaterial,
                                                         materialProperty: materialProperty)
        if case .unsupportedVersion(let specVersion) = resolution {
            resources.logOnce("mtoonSpecVersion-\(specVersion)", """
                Material \(index) declares VRMC_materials_mtoon specVersion \(specVersion), which this \
                renderer does not implement, so it renders as an Unlit approximation.
                """)
        }
        resources.mtoonResolutionCache[index] = resolution
        return resolution
    }

    /// The MToon material model describing the material at `index`, or nil when it
    /// carries none this renderer can read.
    func mtoonDescriptor(withMaterialIndex index: Int) throws -> MToonMaterialDescriptor? {
        try mtoonResolution(withMaterialIndex: index).descriptor
    }

    /// Whether the built-in path draws the material at `index` with `UnlitMaterial`: MToon
    /// and the Unlit variants are not PBR. Unreadable MToon is still MToon, so it takes the
    /// same Unlit approximation.
    private func drawsUnlit(withMaterialIndex index: Int) throws -> Bool {
        let (gltfMaterial, materialProperty) = try materialSource(withMaterialIndex: index)
        let isUnlit = materialProperty?.shader.lowercased().contains("unlit") == true
            || gltfMaterial.extensions?.materialsUnlit != nil
        return try mtoonResolution(withMaterialIndex: index).isMToon || isUnlit
    }

    /// The glTF material and, for VRM 0.x, the Unity material property describing it.
    /// Both are array lookups, so neither is cached.
    private func materialSource(withMaterialIndex index: Int) throws -> (GLTF.Material, VRM0.MaterialProperty?) {
        (try gltf.load(\.materials, at: index), resources.profile?.vrm0MaterialProperty(atMaterialIndex: index))
    }

    /// A fresh mutable runtime state for the material, made by the material on screen,
    /// so it always describes what is actually drawn.
    func makeAnimatableMaterialState(forMaterialIndex index: Int) -> (any VRMAnimatableMaterialState)? {
        (try? shadedMaterial(withMaterialIndex: index))?.makeAnimatableState?()
    }

    /// Whether the blended parts of the model draw in the order of their render queues, which
    /// takes several queues or a pass that draws after its material.
    private func modelKeepsQueueOrder() throws -> Bool {
        if let cachedModelKeepsQueueOrder { return cachedModelKeepsQueueOrder }
        let blended = try drawnMaterialIndices().map { try shadedMaterial(withMaterialIndex: $0) }
            .filter { $0.renderQueue != nil }
        let keepsQueueOrder = Set(blended.map(\.renderQueue)).count > 1
            || blended.contains { $0.additionalPasses.contains(where: \.drawsAfterMaterial) }
        cachedModelKeepsQueueOrder = keepsQueueOrder
        return keepsQueueOrder
    }

    func drawnMaterialIndices() throws -> Set<Int> {
        try resources.reader().drawnMaterialIndices(of: drawnMeshes())
    }

    /// The textures the material at `index` samples: the glTF slots, whatever its
    /// extensions name, read as written so an unmodeled extension counts too, and
    /// whatever the profile names beside the material.
    func textureIndices(ofMaterialAt index: Int) -> Set<Int> {
        guard let material = gltf.materials[safe: index] else { return [] }
        var indices = Set([material.normalTexture?.index,
                           material.occlusionTexture?.index,
                           material.emissiveTexture?.index,
                           material.pbrMetallicRoughness?.baseColorTexture?.index,
                           material.pbrMetallicRoughness?.metallicRoughnessTexture?.index].compactMap { $0 })
        for (_, extensionValue) in material.extensions?.raw ?? [:] {
            for (key, slot) in extensionValue.dictionaryValue where key.hasSuffix("Texture") {
                if let texture = slot.dictionaryValue["index"]?.indexValue { indices.insert(texture) }
            }
        }
        return indices.union(resources.profile?.extraTextureIndices(ofMaterialAt: index) ?? [])
    }

    /// One image's share of the texture prepare pass: the decode, and whatever per-pixel
    /// bakes the materials sampling it ask for.
    private struct TextureWork: Sendable {
        let imageIndex: Int
        var bakes: Set<GLTFImageBake> = []
        var splitsMetallicRoughness = false
    }

    private struct PreparedTexture: @unchecked Sendable {
        let imageIndex: Int
        let image: CGImage
        let bakes: [(bake: GLTFImageBake, image: CGImage)]
        let metallicRoughness: (metal: CGImage, rough: CGImage)?
    }

    /// Decodes the texture images and runs their per-pixel bakes off the actor the entity
    /// graph is built on, as ``prepareGeometry()`` does for vertex data.
    ///
    /// Only what the scene draws with is prepared; a texture it misses is decoded during
    /// the build instead.
    func prepareTextures() async throws {
        var work: [Int: TextureWork] = [:]
        func item(forTextureIndex textureIndex: Int) -> Int? {
            guard let source = gltf.textures[safe: textureIndex]?.imageSource else { return nil }
            if work[source] == nil, prepared.images[source] == nil, !resources.reusedImages.contains(source) {
                work[source] = TextureWork(imageIndex: source)
            }
            return source
        }
        for materialIndex in try drawnMaterialIndices() {
            guard let material = gltf.materials[safe: materialIndex] else { continue }
            for texture in textureIndices(ofMaterialAt: materialIndex) {
                _ = item(forTextureIndex: texture)
            }
            if let normal = material.normalTexture, normal.scale != 1,
               let image = item(forTextureIndex: normal.index) {
                work[image]?.bakes.insert(.normalScale(normal.scale))
            }
            if let occlusion = material.occlusionTexture, occlusion.strength != 1,
               let image = item(forTextureIndex: occlusion.index) {
                work[image]?.bakes.insert(.occlusionStrength(occlusion.strength))
            }
            if let emissive = material.emissiveTexture, (try? drawsUnlit(withMaterialIndex: materialIndex)) == false,
               case let tint = Self.emissiveIntensityAndTint(of: material.emission).tint, tint != .one,
               let image = item(forTextureIndex: emissive.index) {
                work[image]?.bakes.insert(.emissiveTint(tint))
            }
            if let metallic = material.pbrMetallicRoughness?.metallicRoughnessTexture,
               let image = item(forTextureIndex: metallic.index) {
                work[image]?.splitsMetallicRoughness = true
            }
        }
        guard !work.isEmpty else { return }

        let document = self.document
        let maxTextureDimension = resources.maxTextureDimension
        let decoded = try await withThrowingTaskGroup(of: PreparedTexture.self) { group in
            for item in work.values {
                group.addTask {
                    try Task.checkCancellation()
                    // Before the bakes and the metallic/roughness split read it, so every
                    // texture derived from this image shrinks with it.
                    let image = try Self.clamped(document.image(at: item.imageIndex),
                                                 to: maxTextureDimension)
                    return PreparedTexture(
                        imageIndex: item.imageIndex,
                        image: image,
                        bakes: try item.bakes.map { ($0, try Self.bakedImage(image, $0)) },
                        metallicRoughness: item.splitsMetallicRoughness
                            ? try metallicRoughnessImages(from: image)
                            : nil
                    )
                }
            }
            var results: [PreparedTexture] = []
            results.reserveCapacity(work.count)
            for try await result in group {
                results.append(result)
            }
            return results
        }
        for result in decoded {
            prepared.images[result.imageIndex] = result.image
            for (bake, image) in result.bakes {
                prepared.bakedImages[GLTFBakedImageKey(imageIndex: result.imageIndex, bake: bake)] = image
            }
            if let split = result.metallicRoughness {
                prepared.metallicRoughnessImages[result.imageIndex] = split
            }
        }
    }

    /// The textures the drawn materials read, by image and semantic, as far as the
    /// document tells ahead of shading. A material asking for one not listed here makes
    /// it on the actor; the answer is only wrong by speed.
    private func requestedTextureKeys() throws -> Set<GLTFResourceCache.ImageTextureKey> {
        var keys: Set<GLTFResourceCache.ImageTextureKey> = []
        func request(_ textureIndex: Int, _ semantic: TextureResource.Semantic) {
            guard let imageIndex = try? gltf.imageIndex(ofTextureAt: textureIndex) else { return }
            keys.insert(.init(imageIndex: imageIndex, semantic: semantic))
        }
        for materialIndex in try drawnMaterialIndices() {
            guard let material = gltf.materials[safe: materialIndex] else { continue }
            if let mtoon = try? mtoonDescriptor(withMaterialIndex: materialIndex) {
                for slot in MToonTextureSlot.allCases {
                    if let texture = mtoon.texture(for: slot) { request(texture.index, slot.semantic) }
                }
                continue
            }
            if let base = material.pbrMetallicRoughness?.baseColorTexture { request(base.index, .color) }
            // Scaled normals, weakened occlusion and tinted emission are baked into their own images first.
            if let emissive = material.emissiveTexture,
               Self.emissiveIntensityAndTint(of: material.emission).tint == .one {
                request(emissive.index, .color)
            }
            if let normal = material.normalTexture, normal.scale == 1 { request(normal.index, .normal) }
            if let occlusion = material.occlusionTexture, occlusion.strength == 1 { request(occlusion.index, .raw) }
        }
        return keys
    }

    private struct TextureUpload: @unchecked Sendable {
        let key: GLTFResourceCache.ImageTextureKey
        let image: CGImage
    }

    private struct UploadedTexture: @unchecked Sendable {
        let key: GLTFResourceCache.ImageTextureKey
        let texture: TextureResource
    }

    /// Makes the textures the build will ask for, all at once and off the actor, so the
    /// build finds them cached: uploaded one at a time on the actor, they are the larger
    /// part of building a textured model.
    private func makeTextureResources() async throws {
        var uploads: [TextureUpload] = []
        for key in try requestedTextureKeys() where resources.textureCache[key] == nil {
            uploads.append(TextureUpload(key: key, image: uploadedImage(try image(withImageIndex: key.imageIndex),
                                                                        semantic: key.semantic)))
        }
        guard !uploads.isEmpty else { return }
        let uploaded = try await withThrowingTaskGroup(of: UploadedTexture.self) { group in
            for upload in uploads {
                group.addTask {
                    try Task.checkCancellation()
                    let texture = try await TextureResource(image: upload.image,
                                                            withName: nil,
                                                            options: .init(semantic: upload.key.semantic))
                    return UploadedTexture(key: upload.key, texture: texture)
                }
            }
            var results: [UploadedTexture] = []
            results.reserveCapacity(uploads.count)
            for try await result in group {
                results.append(result)
            }
            return results
        }
        for result in uploaded {
            resources.textureCache[result.key] = result.texture
        }
    }

    func texture(withTextureIndex index: Int, semantic: TextureResource.Semantic = .color) throws -> TextureResource {
        let key = GLTFResourceCache.ImageTextureKey(imageIndex: try gltf.imageIndex(ofTextureAt: index),
                                                    semantic: semantic)
        if let cache = resources.textureCache[key] { return cache }
        let cgImage = try image(withImageIndex: key.imageIndex)
        let texture = try makeTextureResource(cgImage, semantic: semantic)
        resources.textureCache[key] = texture
        return texture
    }

    private func makeTextureResource(_ image: CGImage, semantic: TextureResource.Semantic) throws -> TextureResource {
        let started = ContinuousClock.now
        defer {
            timings.textureResources += ContinuousClock.now - started
            timings.textureResourceCount += 1
        }
        return try TextureResource(image: uploadedImage(image, semantic: semantic), options: .init(semantic: semantic))
    }

    /// The image RealityKit reads `semantic` from: a color image tagged for the output color space.
    private func uploadedImage(_ image: CGImage, semantic: TextureResource.Semantic) -> CGImage {
        semantic == .color ? resources.outputColorSpace.colorImage(image) : image
    }

    func materialTexture(withTextureIndex index: Int,
                         semantic: TextureResource.Semantic = .color) throws -> MaterialParameters.Texture {
        let texture = try texture(withTextureIndex: index, semantic: semantic)
        let sampler = try sampler(withTextureIndex: index)
        return MaterialParameters.Texture(texture, sampler: sampler)
    }

    func sampler(withTextureIndex index: Int) throws -> MaterialParameters.Texture.Sampler {
        let samplerIndex = try gltf.load(\.textures, at: index).sampler
        if let cache = resources.samplerCache[samplerIndex] {
            return cache
        }
        let descriptor = MTLSamplerDescriptor()
        applySampler(try samplerIndex.map { try gltf.load(\.samplers, at: $0) }, to: descriptor)
        let sampler = MaterialParameters.Texture.Sampler(descriptor)
        resources.samplerCache[samplerIndex] = sampler
        return sampler
    }

    /// The glTF sampler a texture references, or nil when it uses the defaults.
    func gltfSampler(withTextureIndex index: Int) throws -> GLTF.Sampler? {
        guard let samplerIndex = try gltf.load(\.textures, at: index).sampler else { return nil }
        return try gltf.load(\.samplers, at: samplerIndex)
    }

    private func applySampler(_ sampler: GLTF.Sampler?, to descriptor: MTLSamplerDescriptor) {
        descriptor.magFilter = (sampler?.magFilter ?? .LINEAR).metalFilter
        let (min, mip) = (sampler?.minFilter ?? .LINEAR_MIPMAP_LINEAR).metalFilters
        descriptor.minFilter = min
        descriptor.mipFilter = mip
        descriptor.sAddressMode = (sampler?.wrapS ?? .REPEAT).metalAddressMode
        descriptor.tAddressMode = (sampler?.wrapT ?? .REPEAT).metalAddressMode
    }

    /// The decoded image at `index`: what the prepare pass decoded, or a decode on the
    /// spot for one it did not reach. Kept for the rest of the load, since one image may
    /// be read as several textures.
    func image(withImageIndex index: Int) throws -> CGImage {
        if let cache = prepared.images[index] { return cache }
        let image = try Self.clamped(document.image(at: index), to: resources.maxTextureDimension)
        prepared.images[index] = image
        return image
    }

    /// An image no larger than `limit` on its longest side, redrawn at that size when it is.
    ///
    /// Whether a document's textures are oversized is a question about the app's output
    /// resolution rather than about the document, so nothing is resized without a limit.
    nonisolated static func clamped(_ image: @autoclosure () throws -> CGImage, to limit: Int?) rethrows -> CGImage {
        let image = try image()
        guard let limit, limit > 0, max(image.width, image.height) > limit else { return image }
        let scale = Double(limit) / Double(max(image.width, image.height))
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        func context(space: CGColorSpace?, bitmapInfo: UInt32) -> CGContext? {
            guard let space else { return nil }
            return CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                             space: space, bitmapInfo: bitmapInfo)
        }
        // Core Graphics draws into no non-premultiplied alpha format, which is how a PNG
        // with alpha decodes, so such an image is redrawn as premultiplied RGBA.
        guard let context = context(space: image.colorSpace, bitmapInfo: image.bitmapInfo.rawValue)
                ?? context(space: CGColorSpace(name: CGColorSpace.sRGB),
                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              // A failed resize is not worth failing the load over.
              let resized: CGImage = {
                  context.interpolationQuality = .high
                  context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                  return context.makeImage()
              }() else { return image }
        return resized
    }

    /// The normal map a material samples, with `normalTexture.scale` applied.
    private func normalTextureParameter(_ info: GLTF.Material.NormalTextureInfo) throws -> MaterialParameters.Texture {
        guard info.scale != 1 else {
            return try materialTexture(withTextureIndex: info.index, semantic: .normal)
        }
        return try bakedTexture(withTextureIndex: info.index, bake: .normalScale(info.scale))
    }

    /// The occlusion map a material samples, with `occlusionTexture.strength` applied.
    private func occlusionTextureParameter(_ info: GLTF.Material.OcclusionTextureInfo) throws -> MaterialParameters.Texture {
        guard info.strength != 1 else {
            return try materialTexture(withTextureIndex: info.index, semantic: .raw)
        }
        return try bakedTexture(withTextureIndex: info.index, bake: .occlusionStrength(info.strength))
    }

    /// A texture with one of glTF's factors baked into its pixels.
    private func bakedTexture(withTextureIndex index: Int, bake: GLTFImageBake) throws -> MaterialParameters.Texture {
        let key = GLTFBakedImageKey(imageIndex: try gltf.imageIndex(ofTextureAt: index), bake: bake)
        let resource: TextureResource
        if let cached = resources.bakedTextureCache[key] {
            resource = cached
        } else {
            // Baked by the prepare pass off-actor, or now for a texture it missed.
            let baked = try prepared.bakedImages[key] ?? Self.bakedImage(try image(withImageIndex: key.imageIndex), bake)
            resource = try makeTextureResource(baked, semantic: bake.semantic)
            resources.bakedTextureCache[key] = resource
        }
        return MaterialParameters.Texture(resource, sampler: try sampler(withTextureIndex: index))
    }

    nonisolated static func bakedImage(_ image: CGImage, _ bake: GLTFImageBake) throws -> CGImage {
        switch bake {
        case .normalScale(let scale): try scaledNormalImage(image, scale: scale)
        case .occlusionStrength(let strength): try weakenedOcclusionImage(image, strength: strength)
        case .emissiveTint(let tint): try tintedColorImage(image, tint: tint)
        }
    }

    /// glTF scales a sampled normal's x and y by `normalTexture.scale` and renormalizes
    /// it, which the map can carry itself.
    nonisolated static func scaledNormalImage(_ image: CGImage, scale: Float) throws -> CGImage {
        try rewritingPixels(of: image) { pixels, pixelCount in
            for pixel in 0..<pixelCount {
                let offset = pixel * 4
                let decoded = SIMD3<Float>(Float(pixels[offset]),
                                           Float(pixels[offset + 1]),
                                           Float(pixels[offset + 2])) / 127.5 - 1
                let scaled = SIMD3<Float>(decoded.x * scale, decoded.y * scale, decoded.z)
                let length = simd_length(scaled)
                // An unusable texel keeps the neutral, straight-up normal.
                let normal = length > 1e-6 ? scaled / length : SIMD3<Float>(0, 0, 1)
                let encoded = (normal + 1) * 127.5
                pixels[offset] = UInt8(clamping: Int(encoded.x.rounded()))
                pixels[offset + 1] = UInt8(clamping: Int(encoded.y.rounded()))
                pixels[offset + 2] = UInt8(clamping: Int(encoded.z.rounded()))
            }
        }
    }

    /// glTF blends sampled occlusion toward "no occlusion" by `occlusionTexture.strength`,
    /// so a strength of 0 lights the surface as if the map were absent.
    nonisolated static func weakenedOcclusionImage(_ image: CGImage, strength: Float) throws -> CGImage {
        try rewritingPixels(of: image) { pixels, pixelCount in
            for pixel in 0..<pixelCount {
                let offset = pixel * 4
                // glTF keeps occlusion in the red channel; the others follow it so the
                // result reads the same whichever channel is sampled.
                let occlusion = 1 + strength * (Float(pixels[offset]) / 255 - 1)
                let value = UInt8(clamping: Int((occlusion * 255).rounded()))
                pixels[offset] = value
                pixels[offset + 1] = value
                pixels[offset + 2] = value
            }
        }
    }

    /// glTF multiplies a sampled color by its factor in linear space, so each sRGB channel is
    /// decoded, scaled and encoded again.
    nonisolated static func tintedColorImage(_ image: CGImage, tint: SIMD3<Float>) throws -> CGImage {
        let tints = [tint.x, tint.y, tint.z]
        let tables = tints.map { tint in
            (0...255).map { value in
                UInt8(clamping: Int((SRGB.fromLinear(SRGB.toLinear(Float(value) / 255) * tint) * 255).rounded()))
            }
        }
        return try rewritingPixels(of: image) { pixels, pixelCount in
            for pixel in 0..<pixelCount {
                let offset = pixel * 4
                for channel in 0..<3 {
                    pixels[offset + channel] = tables[channel][Int(pixels[offset + channel])]
                }
            }
        }
    }

    /// MToon's single-channel maps in one raw texture, each in the channel VRMC_materials_mtoon
    /// reads it from: shading shift in red, outline width in green, UV animation mask in blue.
    /// CustomMaterial has fewer texture slots than MToon has textures, so one slot carries all
    /// three. One image shared by every set map is used as it is. Nil when none is set.
    func mtoonMaskTexture(shadingShift: Int?, outlineWidth: Int?, uvAnimationMask: Int?) throws -> TextureResource? {
        let textureIndices = [shadingShift, outlineWidth, uvAnimationMask]
        let imageIndices = try textureIndices.map { try $0.map(gltf.imageIndex(ofTextureAt:)) }
        guard let textureIndex = textureIndices.compactMap({ $0 }).first,
              let imageIndex = imageIndices.compactMap({ $0 }).first else { return nil }
        if let cached = resources.mtoonMaskCache[imageIndices] { return cached }
        // RealityKit keeps a grayscale image in one channel, which would read zero from the
        // green and blue the outline width and UV animation mask are read from.
        let isGrayscale = try image(withImageIndex: imageIndex).colorSpace?.model == .monochrome
        let resource: TextureResource
        if Set(imageIndices.compactMap { $0 }).count > 1 || isGrayscale {
            let packed = try Self.channelPackedImage(try imageIndices.map { try $0.map(image(withImageIndex:)) })
            resource = try makeTextureResource(packed, semantic: .raw)
        } else {
            resource = try texture(withTextureIndex: textureIndex, semantic: .raw)
        }
        resources.mtoonMaskCache[imageIndices] = resource
        return resource
    }

    /// An image whose channel `n` is channel `n` of `sources[n]`, each drawn at the size of the
    /// largest. A missing source leaves its channel white.
    nonisolated static func channelPackedImage(_ sources: [CGImage?]) throws -> CGImage {
        let width = sources.compactMap { $0?.width }.max() ?? 1
        let height = sources.compactMap { $0?.height }.max() ?? 1
        let bytesPerPixel = 4
        var packed = [UInt8](repeating: 255, count: width * height * bytesPerPixel)
        for (channel, source) in sources.enumerated() {
            guard let source else { continue }
            let pixels = try rgba8Pixels(of: source, width: width, height: height)
            for pixel in 0..<(width * height) {
                packed[pixel * bytesPerPixel + channel] = pixels[pixel * bytesPerPixel + channel]
            }
        }
        guard let provider = CGDataProvider(data: Data(packed) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * bytesPerPixel, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false,
                                  intent: .defaultIntent) else {
            throw VRMError._dataInconsistent("failed to create CGImage")
        }
        return image
    }

    /// `image` drawn into 8-bit RGBA at `width` x `height`.
    private nonisolated static func rgba8Pixels(of image: CGImage, width: Int, height: Int) throws -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        try pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          // The maps are data, not color: alpha must not premultiply them.
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
                throw VRMError._dataInconsistent("failed to create cgcontext")
            }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return pixels
    }

    private nonisolated static func rewritingPixels(of image: CGImage,
                                                    _ rewrite: (UnsafeMutablePointer<UInt8>, Int) -> Void) throws -> CGImage {
        try withRGBA8Pixels(of: image) { context, pixels, pixelCount in
            rewrite(pixels, pixelCount)
            return try context.makeImage() ??? .dataInconsistent("failed to create CGImage")
        }
    }

    /// Draws `image` into a freshly allocated 8-bit RGBA buffer and hands `body` that
    /// buffer, its pixel count and the context behind it, valid only for the call.
    private nonisolated static func withRGBA8Pixels<Result>(
        of image: CGImage,
        _ body: (CGContext, UnsafeMutablePointer<UInt8>, Int) throws -> Result
    ) throws -> Result {
        let bytesPerPixel = 4
        let pixelCount = image.width * image.height
        let pixels = UnsafeMutablePointer<UInt8>.allocate(capacity: pixelCount * bytesPerPixel)
        defer { pixels.deallocate() }

        guard let context = CGContext(
            data: UnsafeMutableRawPointer(pixels),
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerPixel * image.width,
            space: CGColorSpaceCreateDeviceRGB(),
            // The maps are data, not color: alpha must not premultiply them.
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            throw VRMError._dataInconsistent("failed to create cgcontext")
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return try body(context, pixels, pixelCount)
    }

    private func metallicRoughnessTextures(withTextureIndex index: Int) throws -> (metal: MaterialParameters.Texture, rough: MaterialParameters.Texture) {
        let imageIndex = try gltf.imageIndex(ofTextureAt: index)
        let split: (metal: TextureResource, rough: TextureResource)
        if let cache = resources.metallicRoughnessCache[imageIndex] {
            split = cache
        } else {
            // Split by the prepare pass off-actor, or now for an image it missed.
            let images = try prepared.metallicRoughnessImages[imageIndex]
                ?? metallicRoughnessImages(from: try image(withImageIndex: imageIndex))
            // Metallic / roughness are linear data; .color would apply an sRGB conversion.
            let textures = (try makeTextureResource(images.metal, semantic: .raw),
                            try makeTextureResource(images.rough, semantic: .raw))
            resources.metallicRoughnessCache[imageIndex] = textures
            split = textures
        }
        let sampler = try sampler(withTextureIndex: index)
        return (MaterialParameters.Texture(split.metal, sampler: sampler),
                MaterialParameters.Texture(split.rough, sampler: sampler))
    }

    private func applyAlphaMode(_ mode: GLTF.Material.AlphaMode,
                                alphaCutoff: Float,
                                to material: inout UnlitMaterial) {
        let settings = GLTFAlphaModeSettings(mode, alphaCutoff: alphaCutoff)
        material.blending = settings.isTransparent ? .transparent(opacity: .init(scale: 1.0)) : .opaque
        material.opacityThreshold = settings.opacityThreshold
    }

    private func applyAlphaMode(_ mode: GLTF.Material.AlphaMode,
                                alphaCutoff: Float,
                                to material: inout PhysicallyBasedMaterial) {
        let settings = GLTFAlphaModeSettings(mode, alphaCutoff: alphaCutoff)
        material.blending = settings.isTransparent ? .transparent(opacity: .init(scale: 1.0)) : .opaque
        material.opacityThreshold = settings.opacityThreshold
    }

    /// The joints of the skin at `index`, parents first, as RealityKit poses them.
    func skeleton(withSkinIndex index: Int) throws -> MeshResource.Skeleton {
        if let cache = try loadCached(resources.skeletons, at: index, of: "skin") { return cache }
        let skin = try loadCached(resources.reader().skins, at: index, of: "skin")
        let nodes = gltf.nodes
        let joints = skin.joints.indices.map { joint in
            let nodeIndex = skin.joints[joint]
            return MeshResource.Skeleton.Joint(name: nodes[nodeIndex].name ?? "joint_\(nodeIndex)",
                                               parentIndex: skin.parents[joint],
                                               inverseBindPoseMatrix: skin.inverseBindMatrices[joint],
                                               restPoseTransform: nodes[nodeIndex].localTransform)
        }
        let skeleton = MeshResource.Skeleton(id: "skin_\(index)", joints: joints)
        resources.skeletons[index] = skeleton
        return skeleton
    }

    /// Binds the skinned models of a freshly cloned mesh to this scene's joints.
    private func registerSkinBindings(in meshRoot: Entity) throws {
        for modelEntity in meshRoot.modelEntitiesInHierarchy {
            guard let skinIndex = modelEntity.components[GLTFSkinIndexComponent.self]?.skinIndex else {
                continue
            }
            let skeleton = try self.skeleton(withSkinIndex: skinIndex)
            let jointEntities: [Entity]
            if let cached = jointEntitiesBySkin[skinIndex] {
                jointEntities = cached
            } else {
                // In the skeleton's order, parents first, which the pose follows.
                jointEntities = try loadCached(resources.reader().skins, at: skinIndex, of: "skin").joints.map {
                    try node(withNodeIndex: $0)
                }
                jointEntitiesBySkin[skinIndex] = jointEntities
            }
            root.registerSkinBinding(modelEntity: modelEntity,
                                     skeleton: skeleton,
                                     jointEntities: jointEntities)
        }
    }

    private func registerMaterialBindings(in meshRoot: Entity) {
        for modelEntity in meshRoot.modelEntitiesInHierarchy {
            guard let slots = modelEntity.components[GLTFMaterialSlotsComponent.self] else { continue }
            for (slot, materialIndex) in slots.materialIndices.enumerated() {
                guard let materialIndex else { continue }
                root.registerMaterialBinding(modelEntity: modelEntity,
                                             slot: slot,
                                             materialIndex: materialIndex,
                                             builder: self)
            }
        }
    }

    /// glTF's default material for a primitive that names none: lit, white, fully
    /// metallic and rough.
    static func defaultMaterial() -> Material {
        var material = PhysicallyBasedMaterial()
        material.baseColor = .init(tint: .white)
        material.metallic = .init(floatLiteral: 1.0)
        material.roughness = .init(floatLiteral: 1.0)
        return material
    }

}

#endif
