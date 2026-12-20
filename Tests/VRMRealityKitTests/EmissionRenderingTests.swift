#if canImport(RealityKit)
import Foundation
import RealityKit
import Testing
import VRMKit
import VRMTestSupport
@testable import VRMRealityKit

/// What a PBR material's `emissiveFactor` and `emissiveTexture` put on screen, which
/// glTF defines as their product.
@Suite
@MainActor
struct EmissionRenderingTests {
    private static let size = 32
    private static let maximumRenderAttempts = 3

    /// One factor over one texture color. Each channel the factor names glows as the
    /// texture does under a white factor, and the others not at all.
    struct Case: Sendable, CustomTestStringConvertible {
        let factor: SIMD3<Float>
        let texel: SIMD3<UInt8>

        var testDescription: String { "factor \(factor), texel \(texel)" }
    }

    @Test(arguments: [
        // A black factor turns a lit texture off.
        Case(factor: SIMD3(0, 0, 0), texel: SIMD3(255, 255, 255)),
        Case(factor: SIMD3(1, 0, 0), texel: SIMD3(255, 128, 64)),
        Case(factor: SIMD3(0, 1, 1), texel: SIMD3(255, 128, 64)),
    ])
    func emissionIsTheFactorTimesTheTexture(_ testCase: Case) async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *), OffscreenRenderer.isAvailable else { return }
        let rendered = try await centerColor(factor: testCase.factor, texel: testCase.texel)
#if os(visionOS)
        guard rendered != .zero else { return }
#endif
        let dark = try await centerColor(factor: .zero, texel: SIMD3(repeating: 0))
        let lit = try await centerColor(factor: SIMD3(repeating: 1), texel: testCase.texel)
        let expected = SIMD3<Float>((0..<3).map { testCase.factor[$0] > 0 ? lit[$0] : dark[$0] })
        #expect(abs(rendered - expected).max() < 12, "\(rendered), expected \(expected)")
    }

    /// A black texture glows nowhere, even under a white factor.
    @Test
    func aBlackTextureGlowsNowhere() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *), OffscreenRenderer.isAvailable else { return }
        let rendered = try await centerColor(factor: SIMD3(repeating: 1), texel: SIMD3(repeating: 0))
#if os(visionOS)
        guard rendered != .zero else { return }
#endif
        let dark = try await centerColor(factor: .zero, texel: SIMD3(repeating: 0))
        #expect(abs(rendered - dark).max() < 12, "\(dark) -> \(rendered)")
    }

    /// A dimmer factor dims the texture rather than being outshone by it.
    @Test
    func aGrayFactorScalesTheTexture() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *), OffscreenRenderer.isAvailable else { return }
        let full = try await centerColor(factor: SIMD3(repeating: 1), texel: SIMD3(repeating: 200))
#if os(visionOS)
        guard full != .zero else { return }
#endif
        let half = try await centerColor(factor: SIMD3(repeating: 0.5), texel: SIMD3(repeating: 200))
        let dark = try await centerColor(factor: .zero, texel: SIMD3(repeating: 0))
        #expect(full.max() > dark.max() + 60, "the texture must glow: \(dark) -> \(full)")
        #expect(half.max() > dark.max() + 20, "half the factor must still glow: \(dark) -> \(half)")
        #expect(half.max() < full.max() - 20, "half the factor must dim it: \(full) -> \(half)")
    }

    /// `KHR_materials_emissive_strength` scales the factor, with a texture and without one.
    @Test(arguments: [SIMD3<UInt8>(repeating: 200), nil])
    func theStrengthScalesTheFactor(texel: SIMD3<UInt8>?) async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *), OffscreenRenderer.isAvailable else { return }
        let factor = SIMD3<Float>(repeating: 0.25)
        let plain = try await centerColor(factor: factor, texel: texel)
#if os(visionOS)
        guard plain != .zero else { return }
#endif
        let dark = try await centerColor(factor: .zero, texel: texel)
        let off = try await centerColor(factor: factor, strength: 0, texel: texel)
        let bright = try await centerColor(factor: factor, strength: 8, texel: texel)
        #expect(abs(off - dark).max() < 12, "no strength must not glow: \(dark) -> \(off)")
        #expect(bright.min() > plain.max() + 20, "a strength above 1 must brighten it: \(plain) -> \(bright)")
    }

    @available(iOS 18.0, macOS 15.0, visionOS 2.0, *)
    private func centerColor(factor: SIMD3<Float>, strength: Float? = nil,
                             texel: SIMD3<UInt8>?) async throws -> SIMD3<Float> {
        var attempts = 1
        while true {
            let entity = try await GLTFEntityLoader(withData: Self.quadGLTF(factor: factor, strength: strength, texel: texel)).loadEntity()
            let rendered = try OffscreenRenderer.render(entity, size: Self.size)
            let center = rendered[Self.size / 2][Self.size / 2]
            // RealityKit hands back a blank frame now and then; the quad's specular
            // highlight keeps a drawn one from ever being exactly black.
            if center != .zero || attempts == Self.maximumRenderAttempts { return center }
            attempts += 1
        }
    }

    /// A quad covering x, y in [-1, 1] whose black, rough, dielectric surface shows
    /// little but its emission, textured with one `texel` color if there is one.
    @available(iOS 18.0, macOS 15.0, visionOS 2.0, *)
    private static func quadGLTF(factor: SIMD3<Float>, strength: Float?, texel: SIMD3<UInt8>?) throws -> Data {
        var buffer = Data(littleEndianFloats: [-1, -1, 0, 1, -1, 0, 1, 1, 0, -1, 1, 0,
                                               0, 1, 1, 1, 1, 0, 0, 0])
        let indexOffset = buffer.count
        buffer.appendLittleEndian([0, 1, 2, 0, 2, 3])

        let png = try OffscreenRenderer.makeTexturePNG(size: 2) { _, _ in texel ?? .zero }
        var material: JSONObject = [
            "pbrMetallicRoughness": [
                "baseColorFactor": [0, 0, 0, 1],
                "metallicFactor": 0,
                "roughnessFactor": 1,
            ],
            "emissiveFactor": .numbers([factor.x, factor.y, factor.z]),
        ]
        if texel != nil {
            material["emissiveTexture"] = ["index": 0]
        }
        if let strength {
            material["extensions"] = ["KHR_materials_emissive_strength": ["emissiveStrength": .double(Double(strength))]]
        }
        let json: JSONObject = [
            "asset": ["version": "2.0"],
            "scene": 0,
            "scenes": [["nodes": [0]]],
            "nodes": [["mesh": 0]],
            "meshes": [["primitives": [[
                "attributes": ["POSITION": 0, "TEXCOORD_0": 1],
                "indices": 2,
                "material": 0,
            ]]]],
            "materials": [.object(material)],
            "textures": [["source": 0]],
            "images": [["uri": .string("data:image/png;base64,\(png.base64EncodedString())")]],
            "buffers": [[
                "uri": .string("data:application/octet-stream;base64,\(buffer.base64EncodedString())"),
                "byteLength": .int(buffer.count),
            ]],
            "bufferViews": [
                ["buffer": 0, "byteOffset": 0, "byteLength": 48],
                ["buffer": 0, "byteOffset": 48, "byteLength": 32],
                ["buffer": 0, "byteOffset": .int(indexOffset), "byteLength": 12],
            ],
            "accessors": [
                ["bufferView": 0, "componentType": 5126, "count": 4, "type": "VEC3",
                 "min": [-1, -1, 0], "max": [1, 1, 0]],
                ["bufferView": 1, "componentType": 5126, "count": 4, "type": "VEC2"],
                ["bufferView": 2, "componentType": 5123, "count": 6, "type": "SCALAR"],
            ],
        ]
        return try JSONValue.object(json).serialized()
    }
}
#endif
