#if canImport(RealityKit)
import Foundation
import Metal
import simd
import VRMKit

/// One deformed vertex as the kernel writes it and the `LowLevelMesh` reads it.
struct GLTFDeformedVertex {
    static let stride = 48
    static let positionOffset = 0
    static let normalOffset = 12
    static let tangentOffset = 24
    static let bitangentOffset = 36
}

/// Matches `Uniforms` in ``GLTFDeformationKernel``.
struct GLTFDeformationUniforms {
    var vertexCount: UInt32
    var activeTargetCount: UInt32
    var hasNormals: UInt32
    var hasTangents: UInt32
    var isSkinned: UInt32
    var outputCount: UInt32
}

/// The Metal state every deformed mesh in the process shares.
@available(iOS 18.0, macOS 15.0, visionOS 2.0, *)
@MainActor
final class GLTFDeformationContext {
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let pipeline: MTLComputePipelineState
    /// Bound where a mesh has no data for an input or output, so every buffer slot is filled.
    let emptyBuffer: MTLBuffer
    let meshes = GLTFLowLevelMeshPool()

    /// Metal's API validation rejects a buffer shorter than one element of its argument,
    /// even one the kernel never reads, so this fits the largest element.
    private static let emptyBufferLength = max(MemoryLayout<simd_float4x4>.stride, GLTFDeformedVertex.stride)

    private static var cached: Result<GLTFDeformationContext, Error>?

    /// A failure to make it is cached, so every later load fails the same way.
    static func shared() throws -> GLTFDeformationContext {
        if let cached { return try cached.get() }
        let result = Result { try GLTFDeformationContext() }
        cached = result
        return try result.get()
    }

    private init() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw VRMError._notSupported("mesh deformation needs a Metal device")
        }
        guard let commandQueue = device.makeCommandQueue(),
              let emptyBuffer = device.makeBuffer(length: Self.emptyBufferLength, options: .storageModeShared) else {
            throw VRMError._notSupported("mesh deformation could not make a Metal command queue")
        }
        let library = try device.makeLibrary(source: GLTFDeformationKernel.source, options: nil)
        guard let function = library.makeFunction(name: GLTFDeformationKernel.functionName) else {
            throw VRMError._notSupported("the mesh deformation kernel is missing from its library")
        }
        self.device = device
        self.commandQueue = commandQueue
        self.pipeline = try device.makeComputePipelineState(function: function)
        self.emptyBuffer = emptyBuffer
    }
}
#endif
