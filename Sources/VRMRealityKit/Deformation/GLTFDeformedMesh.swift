#if canImport(RealityKit)
import Foundation
import Metal
import RealityKit
import simd
import VRMKit
import VRMKitRuntime

/// One drawn copy of a merged mesh: the `LowLevelMesh` it renders from, and the
/// pose and morph weights the vertices in it were last deformed with.
///
/// The loader skins and morphs on the GPU itself rather than through RealityKit's
/// deformation, which on OS 27 allocates and frees GPU buffers every frame for
/// every deformed mesh. A mesh whose joints and weights did not move is not dispatched.
@available(iOS 18.0, macOS 15.0, visionOS 2.0, *)
@MainActor
final class GLTFDeformedMesh {
    let source: GLTFMeshSource
    /// The slots of the source this mesh draws, in the order of the entity's materials.
    /// Every entity drawing one mesh shares its vertex array and draws its own slots.
    let drawnSlots: [Int]
    /// The mesh drawn, borrowed from the context's pool, which lends it to another mesh once
    /// this one is gone.
    private let lease: GLTFLowLevelMeshPool.Lease
    var lowLevelMesh: LowLevelMesh { lease.mesh }
    var meshResource: MeshResource { lease.resource }

    /// One weight per morph target, positionally as glTF defines them.
    private(set) var blendShapeWeights: [Float]
    /// The skeleton pose the mesh was last solved against, each joint in the space of
    /// the joint above it, as ``GLTFEntity`` solves it.
    private(set) var jointTransforms: [Transform]?

    /// A copy taken off a live mesh draws what the mesh drew when it was taken, and
    /// never deforms again.
    let isFrozen: Bool

    private var needsDeformation = false
    /// Whether the visible slots cover anything, drawn here or by a caller drawing them itself.
    /// A mesh showing nothing, such as a hidden render pass, is not deformed until something
    /// of it shows again.
    private var showsAnything = true
    /// Whether a dispatch would change what the mesh draws.
    var isDeformationPending: Bool {
        needsDeformation && showsAnything && !isFrozen && source.isDeformable
    }
    /// What the CPU writes for one dispatch to read.
    private struct Inputs {
        let jointMatrices: MTLBuffer?
        let morphWeights: MTLBuffer?
        let activeTargets: MTLBuffer?
        /// The last submit that reads them.
        var reader: MTLCommandBuffer?

        var isFree: Bool {
            guard let reader else { return true }
            return reader.status == .completed || reader.status == .error
        }
    }

    /// The GPU can still be deforming an earlier submit while the next one is encoded, and
    /// writing into what that submit reads moves the vertices it writes: halfway through,
    /// a joint holds its model-space pose without its inverse bind matrix. A set is written
    /// again only once the submit reading it is over, and another one is made while all are busy.
    private var inputs: [Inputs] = []

    var geometry: GLTFMeshGeometry { source.geometry }

    /// Whether a first-person camera draws this mesh differently at all.
    var hasFirstPersonCut: Bool {
        drawnSlots.contains { geometry.slots[$0].firstPersonIndexRange != nil }
    }

    init(source: GLTFMeshSource, drawnSlots: [Int], frozen: Bool = false) throws {
        self.source = source
        self.drawnSlots = drawnSlots
        self.isFrozen = frozen
        let geometry = source.geometry
        lease = try source.context.meshes.lease(source.descriptor)
        let lowLevelMesh = lease.mesh
        lowLevelMesh.withUnsafeMutableIndices { raw in
            geometry.indices.withUnsafeBytes { raw.copyMemory(from: $0) }
        }
        if !geometry.texcoords.isEmpty {
            lowLevelMesh.withUnsafeMutableBytes(bufferIndex: GLTFMeshSource.texcoordBufferIndex) { raw in
                geometry.texcoords.withUnsafeBytes { raw.copyMemory(from: $0) }
            }
        }
        if let index = source.tangentHandednessBufferIndex {
            lowLevelMesh.withUnsafeMutableBytes(bufferIndex: index) { raw in
                source.tangentHandedness.withUnsafeBytes { raw.copyMemory(from: $0) }
            }
        }
        // The rest pose is what the mesh draws until a solve arrives; a static mesh
        // keeps it for good.
        lowLevelMesh.withUnsafeMutableBytes(bufferIndex: 0) { raw in
            guard let base = raw.baseAddress else { return }
            // A pooled mesh can outsize this one, and the rest of it is never drawn.
            let length = min(source.restVertices.length, raw.count)
            base.copyMemory(from: source.restVertices.contents(), byteCount: length)
            memset(base.advanced(by: length), 0, raw.count - length)
        }
        blendShapeWeights = Array(repeating: 0, count: geometry.blendShapeTargetCount)
    }

    // MARK: - Parts

    /// Draws the drawn slots `visibleSlots` says, but those in `hiddenSlots`, cut for a
    /// first-person camera when asked, and returns whether anything is left to draw. A mesh with
    /// nothing to draw keeps its last parts: the entity hides instead.
    func setParts(visibleSlots: [Bool], hiddenSlots: Set<Int>, isFirstPerson: Bool) -> Bool {
        var parts: [LowLevelMesh.Part] = []
        for (materialIndex, slot) in drawnSlots.enumerated()
        where visibleSlots[safe: materialIndex] ?? true && !hiddenSlots.contains(materialIndex) {
            let slot = geometry.slots[slot]
            let range = slot.indexRange(isFirstPerson: isFirstPerson)
            guard !range.isEmpty else { continue }
            parts.append(LowLevelMesh.Part(indexOffset: range.lowerBound * MemoryLayout<UInt32>.stride,
                                           indexCount: range.count,
                                           topology: .triangle,
                                           materialIndex: materialIndex,
                                           bounds: BoundingBox(min: slot.bounds.min, max: slot.bounds.max)))
        }
        let showsAnything = !parts.isEmpty
        // A mesh shown again after a hidden stretch has missed the poses written meanwhile.
        if !self.showsAnything, showsAnything { needsDeformation = true }
        self.showsAnything = showsAnything
        guard showsAnything else { return false }
        lowLevelMesh.parts.replaceAll(parts)
        return true
    }

    var drawnIndexCount: Int {
        lowLevelMesh.parts.reduce(0) { $0 + $1.indexCount }
    }

    // MARK: - Pose and weights

    /// Writes `weights` onto the morph targets positionally, as glTF defines for
    /// `mesh.weights`, `node.weights` and `weights` channels alike.
    func setBlendShapeWeights(_ weights: [Float]) {
        for (target, weight) in weights.enumerated() {
            setBlendShapeWeight(weight, forTarget: target)
        }
    }

    func setBlendShapeWeight(_ weight: Float, forTarget target: Int) {
        guard blendShapeWeights.indices.contains(target), blendShapeWeights[target] != weight else { return }
        blendShapeWeights[target] = weight
        needsDeformation = true
    }

    /// Takes the solved skeleton pose, each joint in its skeleton parent's space. The
    /// skinning matrices are made from it when the mesh is dispatched, so a mesh whose
    /// vertices a sibling's dispatch writes never makes them.
    func setJointTransforms(_ transforms: [Transform]) {
        guard source.skin != nil else { return }
        jointTransforms = transforms
        needsDeformation = true
    }

    // MARK: - Deformation

    /// The buffer this submit's vertices go to, taken from RealityKit before anything is
    /// encoded on `commandBuffer`. Nil when the mesh has nothing to deform.
    func beginDeformation(using commandBuffer: MTLCommandBuffer) -> MTLBuffer? {
        guard isDeformationPending else { return nil }
        needsDeformation = false
        return lowLevelMesh.replace(bufferIndex: 0, using: commandBuffer)
    }

    /// The most vertex buffers one dispatch writes, as many as the kernel has outputs.
    static let maxOutputCount = 8

    /// Encodes this mesh's skinning and morphing into `outputs`, the buffers
    /// ``beginDeformation(using:)`` handed out to it and to the meshes drawing the same
    /// source, on an encoder of `commandBuffer` that already holds the context's pipeline.
    func encodeDeformation(into outputs: [MTLBuffer], with encoder: MTLComputeCommandEncoder,
                           of commandBuffer: MTLCommandBuffer) {
        precondition((1...Self.maxOutputCount).contains(outputs.count))
        let context = source.context
        let geometry = source.geometry
        let inputs = takeInputs(readBy: commandBuffer)

        var activeTargetCount = 0
        if let morphWeights = inputs.morphWeights, let activeTargets = inputs.activeTargets {
            let weights = morphWeights.contents().assumingMemoryBound(to: Float.self)
            let active = activeTargets.contents().assumingMemoryBound(to: UInt32.self)
            for (target, weight) in blendShapeWeights.enumerated() {
                weights[target] = weight
                if weight != 0 {
                    active[activeTargetCount] = UInt32(target)
                    activeTargetCount += 1
                }
            }
        }
        if let jointMatrices = inputs.jointMatrices {
            writeJointMatrices(into: jointMatrices.contents().assumingMemoryBound(to: simd_float4x4.self))
        }

        var uniforms = GLTFDeformationUniforms(vertexCount: UInt32(geometry.vertexCount),
                                               activeTargetCount: UInt32(activeTargetCount),
                                               hasNormals: geometry.normals.isEmpty ? 0 : 1,
                                               hasTangents: geometry.tangents.isEmpty ? 0 : 1,
                                               isSkinned: source.skin == nil ? 0 : 1,
                                               outputCount: UInt32(outputs.count))
        let empty = context.emptyBuffer
        encoder.setBuffer(source.restVertices, offset: 0, index: 0)
        encoder.setBuffer(source.skin?.joints ?? empty, offset: 0, index: 1)
        encoder.setBuffer(source.skin?.weights ?? empty, offset: 0, index: 2)
        encoder.setBuffer(inputs.jointMatrices ?? empty, offset: 0, index: 3)
        encoder.setBuffer(source.blendShapeOffsets ?? empty, offset: 0, index: 4)
        encoder.setBuffer(inputs.morphWeights ?? empty, offset: 0, index: 5)
        encoder.setBuffer(inputs.activeTargets ?? empty, offset: 0, index: 6)
        encoder.setBytes(&uniforms, length: MemoryLayout<GLTFDeformationUniforms>.stride, index: 7)
        for slot in 0..<Self.maxOutputCount {
            encoder.setBuffer(outputs[safe: slot] ?? empty, offset: 0, index: 8 + slot)
        }
        let width = min(context.pipeline.maxTotalThreadsPerThreadgroup, 64)
        // Whole threadgroups rather than `dispatchThreads`: the simulator's Metal device rejects
        // non-uniform threadgroup sizes, and the kernel already ignores threads past the last vertex.
        let groups = (geometry.vertexCount + width - 1) / width
        encoder.dispatchThreadgroups(MTLSize(width: groups, height: 1, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: width, height: 1, depth: 1))
    }

    /// A set of inputs no submit is reading, from here on read by `commandBuffer`.
    private func takeInputs(readBy commandBuffer: MTLCommandBuffer) -> Inputs {
        let index = inputs.firstIndex(where: \.isFree) ?? {
            inputs.append(makeInputs())
            return inputs.count - 1
        }()
        inputs[index].reader = commandBuffer
        return inputs[index]
    }

    private func makeInputs() -> Inputs {
        let device = source.context.device
        let targetCount = geometry.blendShapeTargetCount
        func buffer(length: Int) -> MTLBuffer? {
            device.makeBuffer(length: length, options: .storageModeShared)
        }
        return Inputs(
            jointMatrices: source.skin.flatMap {
                buffer(length: max($0.parentIndices.count, 1) * MemoryLayout<simd_float4x4>.stride)
            },
            morphWeights: geometry.hasBlendShapes ? buffer(length: targetCount * MemoryLayout<Float>.stride) : nil,
            activeTargets: geometry.hasBlendShapes ? buffer(length: targetCount * MemoryLayout<UInt32>.stride) : nil)
    }

    /// Writes the matrices the kernel skins with, each joint's model-space pose times its
    /// inverse bind matrix, one per joint of the skeleton. Identity before the first solve.
    func writeJointMatrices(into matrices: UnsafeMutablePointer<simd_float4x4>) {
        guard let skin = source.skin else { return }
        let parents = skin.parentIndices
        guard let transforms = jointTransforms else {
            for index in parents.indices { matrices[index] = matrix_identity_float4x4 }
            return
        }
        // The skeleton lists parents first, so a parent's model-space pose is settled
        // by the time its child reads it.
        for index in parents.indices {
            let local = index < transforms.count ? transforms[index].matrix : matrix_identity_float4x4
            if let parent = parents[index], parent < index {
                matrices[index] = matrices[parent] * local
            } else {
                matrices[index] = local
            }
        }
        for (index, inverseBind) in skin.inverseBindMatrices.enumerated() {
            matrices[index] = matrices[index] * inverseBind
        }
    }

    /// A copy drawing what this mesh draws now, which never deforms again. Any
    /// deformation still pending on this mesh must have been submitted first: the
    /// copy is taken on the GPU, behind it.
    func makeFrozenCopy() throws -> GLTFDeformedMesh {
        let copy = try GLTFDeformedMesh(source: source, drawnSlots: drawnSlots, frozen: true)
        copy.blendShapeWeights = blendShapeWeights
        copy.jointTransforms = jointTransforms
        if source.isDeformable {
            guard let commandBuffer = source.context.commandQueue.makeCommandBuffer(),
                  let blit = commandBuffer.makeBlitCommandEncoder() else {
                throw VRMError._notSupported("could not copy a deformed mesh")
            }
            let from = lowLevelMesh.read(bufferIndex: 0, using: commandBuffer)
            let to = copy.lowLevelMesh.replace(bufferIndex: 0, using: commandBuffer)
            blit.copy(from: from, sourceOffset: 0, to: to, destinationOffset: 0,
                      size: source.geometry.vertexCount * GLTFDeformedVertex.stride)
            blit.endEncoding()
            commandBuffer.commit()
        }
        return copy
    }
}

/// The deformed mesh a model entity draws. Shared by a plain `clone(recursive:)`,
/// which therefore keeps drawing what its original does; a copy of its own comes from
/// ``GLTFEntity/snapshot()``.
@available(iOS 18.0, macOS 15.0, visionOS 2.0, *)
struct GLTFDeformedMeshComponent: Component {
    let mesh: GLTFDeformedMesh
}

/// What a model entity of a mesh template draws once it is cloned into a scene. A template
/// never joins one, so it borrows no mesh from the pool, which would hold on to it for
/// nothing once the template is gone.
@available(iOS 18.0, macOS 15.0, visionOS 2.0, *)
struct GLTFMeshTemplateComponent: Component {
    let source: GLTFMeshSource
    /// See ``GLTFDeformedMesh/drawnSlots``.
    let drawnSlots: [Int]
    /// The material of each drawn slot, in the order of ``drawnSlots``.
    var materials: [any Material]
    var boundsMargin: Float = 0
}

@available(iOS 18.0, macOS 15.0, visionOS 2.0, *)
extension ModelEntity {
    var deformedMesh: GLTFDeformedMesh? {
        components[GLTFDeformedMeshComponent.self]?.mesh
    }

    /// The vertex data this entity was built from, at rest, for an entity a
    /// ``GLTFEntityLoader`` built. Nil on any other model entity.
    public var gltfMeshGeometry: GLTFMeshGeometry? {
        deformedMesh?.geometry
    }

    /// Draws `mesh` from here on, with the parts the merged-mesh state describes.
    func setDeformedMesh(_ mesh: GLTFDeformedMesh) {
        guard var model = components[ModelComponent.self] else { return }
        model.mesh = mesh.meshResource
        setModel(model, drawing: mesh)
    }

    /// Draws `mesh` through `model`, which already names its mesh resource.
    func setModel(_ model: ModelComponent, drawing mesh: GLTFDeformedMesh) {
        components.set(model)
        components.set(GLTFDeformedMeshComponent(mesh: mesh))
        applyMergedMesh()
    }
}
#endif
