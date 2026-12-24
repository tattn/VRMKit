import Foundation
import SIMDCompat
import Testing
import VRMKit
@testable import VRMKitRuntime

/// Triangles that share vertices are drawn close together, so that the GPU transforms fewer vertices.
@Suite
struct GLTFVertexReuseTests {
    private static let columns = 24
    private static let positions: [SIMD3<Float>] = (0..<columns * columns).map {
        SIMD3(Float($0 % columns), Float($0 / columns), 0)
    }

    /// A grid whose neighboring triangles are listed far apart.
    private static let scattered: [UInt32] = {
        let cells = (0..<columns - 1).flatMap { row in (0..<columns - 1).map { UInt32(row * columns + $0) } }
        let row = UInt32(columns)
        let triangles = cells.flatMap { [[$0, $0 + 1, $0 + row], [$0 + 1, $0 + row + 1, $0 + row]] }
        // A stride with no factor in common with the count visits every triangle once.
        return triangles.indices.flatMap { triangles[$0 * 389 % triangles.count] }
    }()

    /// Each triangle as its corners, the lowest first: the same however the triangles are ordered,
    /// and another one when its winding turns.
    private static func triangles<Corner>(_ indices: [UInt32], _ corner: (Int) -> Corner) -> [String] {
        stride(from: 0, to: indices.count, by: 3).map { start in
            let corners = (0..<3).map { "\(corner(Int(indices[start + $0])))" }
            let first = corners.indices.min { corners[$0] < corners[$1] }!
            return (0..<3).map { corners[(first + $0) % 3] }.joined(separator: " ")
        }
        .sorted()
    }

    @Test
    func testScatteredTrianglesAreDrawnWithFewerTransforms() throws {
        let vertexCount = Self.positions.count
        let order = try #require(GLTFVertexReuse.reordered(Self.scattered, positions: Self.positions))

        #expect(GLTFVertexReuse.transformCount(of: Self.scattered, vertexCount: vertexCount) > vertexCount * 3)
        #expect(GLTFVertexReuse.transformCount(of: order.indices, vertexCount: vertexCount) < vertexCount * 13 / 10)
        #expect(order.vertices.sorted() == Array(0..<UInt32(vertexCount)))
        #expect(order.indices.reduce(into: []) { if $1 == $0.count { $0.append($1) } } == Array(0..<UInt32(vertexCount)))
        #expect(Self.triangles(order.indices) { Self.positions[Int(order.vertices[$0])] }
            == Self.triangles(Self.scattered) { Self.positions[$0] })
    }

    @Test
    func testTrianglesInAGoodOrderAreLeftAsListed() throws {
        let order = try #require(GLTFVertexReuse.reordered(Self.scattered, positions: Self.positions))
        let positions = order.vertices.map { Self.positions[Int($0)] }
        #expect(GLTFVertexReuse.reordered(order.indices, positions: positions) == nil)
    }

    /// The depth test shows the first of two triangles on the same points, on whichever side they face.
    @Test
    func testCoincidentTrianglesAreLeftAsListed() {
        let first = Self.scattered[..<3]
        #expect(GLTFVertexReuse.reordered(Self.scattered + first.reversed(), positions: Self.positions) == nil)
    }

    @Test
    func testEveryAttributeFollowsItsVertexAndBlendedTrianglesKeepTheirOrder() async throws {
        func geometry(alphaMode: String) async throws -> GLTFMeshGeometry {
            let asset = try await GLTFAsset.load(document: GLTFDocument(data: Self.document(alphaMode: alphaMode)))
            return try #require(asset.meshes.first).geometry
        }
        let opaque = try await geometry(alphaMode: "OPAQUE")
        let blended = try await geometry(alphaMode: "BLEND")

        #expect(blended.indices.map { blended.positions[Int($0)] } == Self.scattered.map { Self.positions[Int($0)] })
        #expect(opaque.indices != blended.indices)
        #expect(opaque.positions != blended.positions)
        for geometry in [opaque, blended] {
            let deltas = geometry.blendShapeOffsets(forTarget: 0)
            #expect(Self.triangles(geometry.indices) { geometry.positions[$0] }
                == Self.triangles(Self.scattered) { Self.positions[$0] })
            #expect(deltas == geometry.positions.map(Self.delta))
            #expect(geometry.normals == geometry.positions.map { simd_normalize($0 + SIMD3(0, 0, 1)) })
        }
    }

    private static func delta(of position: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3(position.y, position.x, 1)
    }

    /// The grid with normals and one morph target that both tell its vertices apart.
    private static func document(alphaMode: String) throws -> Data {
        let vectors = [positions, positions.map { simd_normalize($0 + SIMD3(0, 0, 1)) }, positions.map(delta)]
        var buffer = Data()
        for value in vectors.joined() {
            withUnsafeBytes(of: (value.x, value.y, value.z)) { buffer.append(contentsOf: $0) }
        }
        let vectorLength = positions.count * 12
        scattered.withUnsafeBytes { buffer.append(contentsOf: $0) }
        let vectorAccessors = vectors.indices.map {
            ["bufferView": $0, "componentType": 5126, "count": positions.count, "type": "VEC3"] as [String: Any]
        }
        let vectorViews = vectors.indices.map { ["buffer": 0, "byteOffset": $0 * vectorLength, "byteLength": vectorLength] }
        let json: [String: Any] = [
            "asset": ["version": "2.0"],
            "scenes": [["nodes": [0]]],
            "nodes": [["mesh": 0]],
            "meshes": [["primitives": [[
                "attributes": ["POSITION": 0, "NORMAL": 1],
                "indices": vectors.count,
                "material": 0,
                "targets": [["POSITION": 2]],
            ]]]],
            "materials": [["alphaMode": alphaMode]],
            "accessors": vectorAccessors + [
                ["bufferView": vectors.count, "componentType": 5125, "count": scattered.count, "type": "SCALAR"],
            ],
            "bufferViews": vectorViews + [
                ["buffer": 0, "byteOffset": vectors.count * vectorLength, "byteLength": scattered.count * 4],
            ],
            "buffers": [["byteLength": buffer.count,
                         "uri": "data:application/octet-stream;base64," + buffer.base64EncodedString()]],
        ]
        return try JSONSerialization.data(withJSONObject: json)
    }
}
