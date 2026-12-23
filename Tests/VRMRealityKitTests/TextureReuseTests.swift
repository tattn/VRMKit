#if canImport(RealityKit)
import Foundation
import RealityKit
import Testing
import VRMKit
import VRMTestSupport
@testable import VRMRealityKit

/// Loading an edited model again takes the textures of the images the edit left alone.
@Suite
@MainActor
struct TextureReuseTests {
    /// Seed-san with its hair cut out, so a load reads its alpha too, further changed by `modify`.
    private func seedSan(_ modify: (inout [String: JSONValue]) -> Void = { _ in }) throws -> Data {
        try TestSupport.modifiedSeedSanMaterial(name: "cut out hair") { $0["alphaMode"] = .string("MASK") }
            .rewritingSeedSan(modify)
    }

    @Test
    func testImagesOfTheSameBytesAreNeitherDecodedNorUploadedAgain() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        let first = try VRMEntityLoader(withData: try seedSan())
        _ = try await first.loadEntity()

        // An image put before the others moves every index.
        let edited = try VRMEntityLoader(withData: try seedSan { json in
            json["images"] = .objects([["uri": .string(WebPFixture.dataURI)]] + json.objects("images"))
            json["textures"] = .objects(json.objects("textures").map { texture in
                var texture = texture
                texture["source"] = texture["source"]?.intValue.map { .int($0 + 1) }
                return texture
            })
        })
        await edited.reuseTextures(from: first)

        let builder = edited.builder()
        try await builder.prepareTextures()
        #expect(builder.prepared.images.isEmpty)

        _ = try await edited.loadEntity()
        #expect(!first.resources.textureCache.isEmpty)
        #expect(edited.resources.textureCache.count == first.resources.textureCache.count)
        for (key, texture) in first.resources.textureCache {
            #expect(edited.resources.textureCache[.init(imageIndex: key.imageIndex + 1, semantic: key.semantic)] === texture)
        }
        #expect(edited.resources.mtoonMaskCache.count == first.resources.mtoonMaskCache.count)
        #expect(!first.resources.cutoutMasks.isEmpty)
        #expect(edited.resources.cutoutMasks.count == first.resources.cutoutMasks.count)
        #expect(edited.resources.cutoutsDrawnOpaque == first.resources.cutoutsDrawnOpaque)
    }

    @Test
    func testAChangedImageIsDecodedAgain() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        let first = try VRMEntityLoader(withData: try seedSan())
        _ = try await first.loadEntity()
        let changed = try #require(first.resources.textureCache.keys.first).imageIndex

        let edited = try VRMEntityLoader(withData: try seedSan { json in
            var images = json.objects("images")
            images[changed] = ["uri": .string(WebPFixture.dataURI)]
            json["images"] = .objects(images)
        })
        await edited.reuseTextures(from: first)

        let builder = edited.builder()
        try await builder.prepareTextures()
        #expect(Set(builder.prepared.images.keys) == [changed])
        #expect(!edited.resources.textureCache.keys.contains { $0.imageIndex == changed })
    }

    @Test
    func testTexturesOfAnotherSizeLimitAreNotTaken() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *) else { return }
        let first = try VRMEntityLoader(withData: try seedSan(), maxTextureDimension: 64)
        _ = try await first.loadEntity()

        let larger = try VRMEntityLoader(withData: try seedSan(), maxTextureDimension: 128)
        await larger.reuseTextures(from: first)
        #expect(larger.resources.textureCache.isEmpty)
        #expect(larger.resources.reusedImages.isEmpty)
    }
}

private extension Data {
    func rewritingSeedSan(_ modify: (inout [String: JSONValue]) -> Void) throws -> Data {
        try GLBRewriter.rewritingJSON(of: self) { modify(&$0) }
    }
}
#endif
