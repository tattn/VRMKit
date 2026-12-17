#if canImport(RealityKit)
import Foundation
import RealityKit
import Testing
@testable import VRMKit
import VRMKitRuntime
import VRMTestSupport
@testable import VRMRealityKit

/// A model whose vertex attributes `KHR_mesh_quantization` stores as integers, laid out as
/// glTF-Transform's `quantize` writes it.
@Suite
@MainActor
struct MeshQuantizationTests {
    /// Seed-san quantized draws what the float model draws, posed and with expressions on, inside
    /// the same boxes: a skinned mesh scaled back by its inverse bind matrices and an unskinned one
    /// by its node.
    @Test
    func testQuantizedModelDrawsAsTheFloatOne() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        let float = try Self.seedSanWithAnUnskinnedArm()
        let quantized = try Self.quantized(float)
        // What a renderer of its own reads the model through.
        _ = try await GLTFAsset.load(vrm: VRM(data: quantized))

        let expected = try await Self.drawnVertices(of: float)
        let drawn = try await Self.drawnVertices(of: quantized)
        #expect(drawn.keys.sorted() == expected.keys.sorted())
        for (name, expected) in expected {
            let drawn = try #require(drawn[name])
            try #require(drawn.positions.count == expected.positions.count)
            let positionError = zip(drawn.positions, expected.positions).map(simd_distance).max() ?? 0
            let normalError = zip(drawn.normals, expected.normals).map(simd_distance).max() ?? 0
            let texcoordError = zip(drawn.texcoords, expected.texcoords).map(simd_distance).max() ?? 0
            let boundsError = zip(drawn.slotBounds, expected.slotBounds)
                .map { max(simd_distance($0.min, $1.min), simd_distance($0.max, $1.max)) }.max() ?? 0
            // A 16-bit position is within 2e-5 m of the float one over Seed-san's widest mesh,
            // and an 8-bit normal within half a degree.
            #expect(positionError < 1e-4, "\(name)")
            #expect(normalError < 1e-2, "\(name)")
            #expect(texcoordError < 1e-4, "\(name)")
            #expect(drawn.slotBounds.count == expected.slotBounds.count)
            #expect(boundsError < 1e-4, "\(name)")
        }
    }

    // MARK: - Fixture

    /// Seed-san with its robot arm drawn by its node rather than through its skin, so the model
    /// has meshes of both kinds.
    private static func seedSanWithAnUnskinnedArm() throws -> Data {
        try TestSupport.modifiedSeedSanData(name: "unskinned arm") { json in
            json["nodes"] = .objects(json.objects("nodes").map { node in
                var node = node
                if node.string("name") == "robo_arm" {
                    node.removeValue(forKey: "skin")
                }
                return node
            })
        }
    }

    /// `data` as glTF-Transform's `quantize` writes it: positions as normalized shorts over a
    /// cube around each mesh, which the inverse bind matrices of a skinned mesh and the node of
    /// an unskinned one scale and move back; normals as normalized bytes; texture coordinates as
    /// normalized unsigned shorts; and morph displacements as normalized shorts over the cube.
    private static func quantized(_ data: Data) throws -> Data {
        let source = try GLTFDocument(data: data)
        let accessors = AccessorReaderCache(document: source)
        func elements(_ index: Int) throws -> [[Float]] {
            let reader = try accessors.accessor(at: index)
            let width = numberOfComponents(of: reader.accessor.type)
            let components = reader.floatComponents()
            return stride(from: 0, to: components.count, by: width).map { Array(components[$0..<$0 + width]) }
        }

        var document = try GLTFEditableDocument(data: data)
        var dequantizations: [Int: simd_float4x4] = [:]
        for (meshIndex, mesh) in source.gltf.meshes.enumerated() {
            let positions = try mesh.primitives.flatMap { try elements(try #require($0.attributes[.POSITION])) }
                .map { SIMD3($0[0], $0[1], $0[2]) }
            let lower = positions.reduce(SIMD3(repeating: .infinity), simd_min)
            let upper = positions.reduce(SIMD3(repeating: -.infinity), simd_max)
            let center = (lower + upper) / 2
            // The displacements share the cube's scale, so it grows to hold them too.
            let displacements = try mesh.primitives.flatMap { ($0.targets ?? []).compactMap { $0[.POSITION] } }
                .flatMap(elements).joined()
            let scale = max(((upper - lower) / 2).max(), displacements.map(abs).max() ?? 0)

            for (primitiveIndex, primitive) in mesh.primitives.enumerated() {
                var attributes: JSONObject = [:]
                attributes["POSITION"] = .int(try appendNormalized(
                    elements(try #require(primitive.attributes[.POSITION]))
                        .map { position in (0..<3).map { (position[$0] - center[$0]) / scale } },
                    as: Int16.self, to: &document))
                if let normals = primitive.attributes[.NORMAL] {
                    attributes["NORMAL"] = .int(try appendNormalized(elements(normals), as: Int8.self, to: &document))
                }
                if let texcoords = primitive.attributes[.TEXCOORD_0] {
                    attributes["TEXCOORD_0"] = .int(try appendNormalized(elements(texcoords), as: UInt16.self,
                                                                          to: &document))
                }
                let targets: [JSONObject] = try (primitive.targets ?? []).map { target in
                    var quantized: JSONObject = [:]
                    if let displacements = target[.POSITION] {
                        quantized["POSITION"] = .int(try appendNormalized(
                            elements(displacements).map { $0.map { $0 / scale } }, as: Int16.self, to: &document))
                    }
                    if let normals = target[.NORMAL] {
                        quantized["NORMAL"] = .int(try appendNormalized(elements(normals), as: Int16.self,
                                                                         to: &document))
                    }
                    return quantized
                }
                document.json.updateObject(at: meshIndex, in: .meshes) { mesh in
                    mesh.updateObject(at: primitiveIndex, in: "primitives") { primitive in
                        primitive.withObject("attributes") { $0.merge(attributes) { $1 } }
                        if !targets.isEmpty {
                            primitive["targets"] = .objects(targets)
                        }
                    }
                }
            }
            dequantizations[meshIndex] = simd_float4x4(SIMD4(scale, 0, 0, 0), SIMD4(0, scale, 0, 0),
                                                       SIMD4(0, 0, scale, 0), SIMD4(center, 1))
        }

        var skinsScaled: Set<Int> = []
        for (nodeIndex, node) in source.gltf.nodes.enumerated() {
            guard let meshIndex = node.mesh, let dequantization = dequantizations[meshIndex] else { continue }
            guard let skinIndex = node.skin else {
                let transform = try document.transform(nodeAt: GLTFNodeIndex(nodeIndex))
                try document.setTransform(GLTFNodeTransform(matrix: transform.matrix * dequantization),
                                          nodeAt: GLTFNodeIndex(nodeIndex))
                continue
            }
            // A skin binding two meshes would need a copy per cube.
            try #require(skinsScaled.insert(skinIndex).inserted)
            let skin = source.gltf.skins[skinIndex]
            let inverseBinds = try accessors.accessor(at: try #require(skin.inverseBindMatrices)).float4x4Elements()
            let scaled = inverseBinds.flatMap { matrix in
                let product = matrix * dequantization
                return (0..<4).flatMap { column in (0..<4).map { product[column][$0] } }
            }
            let accessor = document.appendAccessors([
                .init(data: GLTFEditableDocument.packed(scaled), type: .MAT4, componentType: .float,
                      count: inverseBinds.count, target: nil)
            ])[0]
            document.json.updateObject(at: skinIndex, in: .skins) { $0["inverseBindMatrices"] = .int(accessor) }
        }
        document.declareExtensions(used: [], required: [GLTFExtension.meshQuantization.rawValue])
        return try document.serialize()
    }

    /// Appends `elements` as normalized `Integer`s, each padded to 4 bytes as
    /// `KHR_mesh_quantization` lays out a vertex attribute, and returns the accessor.
    private static func appendNormalized<Integer: FixedWidthInteger>(_ elements: [[Float]], as _: Integer.Type,
                                                                     to document: inout GLTFEditableDocument) throws -> Int {
        let width = try #require(elements.first?.count)
        let size = MemoryLayout<Integer>.size
        let stride = (width * size + 3) / 4 * 4
        let integers = elements.map { element in
            element.map { Integer((min(max($0, Integer.isSigned ? -1 : 0), 1) * Float(Integer.max)).rounded()) }
        }
        var data = Data(count: elements.count * stride)
        data.withUnsafeMutableBytes { buffer in
            for (index, element) in integers.enumerated() {
                for (component, integer) in element.enumerated() {
                    buffer.storeBytes(of: integer.littleEndian, toByteOffset: index * stride + component * size,
                                      as: Integer.self)
                }
            }
        }
        let type: GLTF.Accessor.`Type` = try #require([2: .VEC2, 3: .VEC3, 4: .VEC4][width])
        let componentType: GLTF.Accessor.ComponentType = switch (size, Integer.isSigned) {
        case (1, true): .byte
        case (1, false): .unsignedByte
        case (2, true): .short
        default: .unsignedShort
        }
        // glTF bounds a normalized accessor by its integers.
        let accessor = document.appendAccessors([
            .init(data: data, type: type, componentType: componentType, count: elements.count, target: .arrayBuffer,
                  bounds: ((0..<width).map { component in Float(integers.lazy.map { $0[component] }.min() ?? 0) },
                           (0..<width).map { component in Float(integers.lazy.map { $0[component] }.max() ?? 0) }))
        ])[0]
        document.json.updateObject(at: accessor, in: .accessors) { $0["normalized"] = .bool(true) }
        let view = try #require(document.json.object(at: accessor, in: .accessors)?.int("bufferView"))
        document.json.updateObject(at: view, in: .bufferViews) { $0["byteStride"] = .int(stride) }
        return accessor
    }

    // MARK: - Drawing

    private struct DrawnVertices {
        var positions: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var texcoords: [SIMD2<Float>] = []
        /// The box RealityKit culls and sorts each slot by, in the model's space.
        var slotBounds: [GLTFBounds] = []
    }

    /// What each model entity draws with the model posed and saying "aa" with its eyes shut, in the
    /// model's space, by the entity's name.
    @available(iOS 18.0, macOS 15.0, visionOS 2.0, *)
    private static func drawnVertices(of data: Data) async throws -> [String: DrawnVertices] {
        let entity = try await VRMEntityLoader(withData: data, shaders: []).loadEntity()
        for (bone, rotation) in [(HumanoidBone.hips, simd_quatf(angle: 0.5, axis: SIMD3(0, 1, 0))),
                                 (.head, simd_quatf(angle: 0.4, axis: SIMD3(1, 0, 0))),
                                 (.leftUpperArm, simd_quatf(angle: 0.7, axis: SIMD3(0, 0, 1)))] {
            try #require(entity.entity(for: bone)).transform.rotation *= rotation
        }
        try #require(entity.instance).setExpressions([.preset(.aa): 1, .preset(.blink): 1])
        entity.invalidateSkinPose()
        entity.flushDeformation()
        try TestSupport.waitForDeformation()

        var drawn: [String: DrawnVertices] = [:]
        for modelEntity in TestSupport.modelEntities(in: entity) {
            guard let mesh = modelEntity.deformedMesh else { continue }
            let toModel = modelEntity.transformMatrix(relativeTo: entity)
            var vertices = DrawnVertices(texcoords: mesh.geometry.texcoords)
            vertices.slotBounds = mesh.geometry.slots.map { slot in
                GLTFBounds(enclosing: (0..<8).map { corner in
                    let point = SIMD3(corner & 1 == 0 ? slot.bounds.min.x : slot.bounds.max.x,
                                      corner & 2 == 0 ? slot.bounds.min.y : slot.bounds.max.y,
                                      corner & 4 == 0 ? slot.bounds.min.z : slot.bounds.max.z)
                    let moved = toModel * SIMD4(point, 1)
                    return SIMD3(moved.x, moved.y, moved.z)
                })
            }
            mesh.lowLevelMesh.withUnsafeBytes(bufferIndex: 0) { raw in
                func vector(at offset: Int) -> SIMD3<Float> {
                    SIMD3((0..<3).map { raw.loadUnaligned(fromByteOffset: offset + 4 * $0, as: Float.self) })
                }
                for index in 0..<mesh.geometry.vertexCount {
                    let base = index * GLTFDeformedVertex.stride
                    let position = vector(at: base + GLTFDeformedVertex.positionOffset)
                    let normal = vector(at: base + GLTFDeformedVertex.normalOffset)
                    let moved = toModel * SIMD4(position, 1)
                    let turned = toModel * SIMD4(normal, 0)
                    vertices.positions.append(SIMD3(moved.x, moved.y, moved.z))
                    vertices.normals.append(simd_normalize(SIMD3(turned.x, turned.y, turned.z)))
                }
            }
            #expect(drawn.updateValue(vertices, forKey: modelEntity.name) == nil)
        }
        return drawn
    }
}
#endif
