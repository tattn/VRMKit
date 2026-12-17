#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation
import Testing
import VRMKit
import VRMTestSupport
@testable import VRMKitRuntime

/// Whether a MASK material's triangles sample only texels its cutoff keeps.
@Suite
struct GLTFCutoutCoverageTests {
    private typealias Coverage = GLTFCutoutCoverage

    /// A 4×4 image's mask at a cutoff of 0.5, opaque but for the texels named.
    private func mask(transparent: [(x: Int, y: Int)]) -> GLTFCutoutMask {
        var alpha = [UInt8](repeating: 255, count: 16)
        for texel in transparent {
            alpha[texel.y * 4 + texel.x] = 0
        }
        return Coverage.ImageAlpha.varying(Coverage.AlphaPlane(width: 4, height: 4, alpha: alpha))
            .mask(belowAlpha: Coverage.threshold(cutoff: 0.5, alphaFactor: 1)!)
    }

    /// One triangle covering the top-left half of the plane.
    private static let topLeft: [SIMD2<Float>] = [SIMD2(0, 0), SIMD2(1, 0), SIMD2(0, 1)]

    /// Triangles drawn over a plane opaque but for one texel, and whether they
    /// sample only opaque texels.
    struct Sample: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let transparent: (x: Int, y: Int)
        var texcoords: [SIMD2<Float>] = GLTFCutoutCoverageTests.topLeft
        var indices: [UInt32] = [0, 1, 2]
        var sampling = GLTFCutoutCoverage.Sampling()
        let samplesOnlyOpaqueTexels: Bool
    }

    @Test(arguments: [
        Sample(testDescription: "triangles over opaque texels", transparent: (3, 3),
               samplesOnlyOpaqueTexels: true),
        Sample(testDescription: "a triangle over a transparent texel", transparent: (0, 0),
               samplesOnlyOpaqueTexels: false),
        Sample(testDescription: "the other winding", transparent: (0, 0), indices: [0, 2, 1],
               samplesOnlyOpaqueTexels: false),
        Sample(testDescription: "repeating UVs wrapping into the plane", transparent: (0, 0),
               texcoords: [SIMD2(1, 1), SIMD2(2, 1), SIMD2(1, 2)],
               sampling: .init(wrapS: .REPEAT, wrapT: .REPEAT), samplesOnlyOpaqueTexels: false),
        Sample(testDescription: "clamped UVs past the plane", transparent: (0, 0),
               texcoords: [SIMD2(1, 1), SIMD2(2, 1), SIMD2(1, 2)],
               sampling: .init(wrapS: .CLAMP_TO_EDGE, wrapT: .CLAMP_TO_EDGE), samplesOnlyOpaqueTexels: true),
        Sample(testDescription: "a texture transform moving the sampled texels", transparent: (3, 3),
               sampling: .init(transform: GLTFUVTransform(scale: SIMD2(1, 1), offset: SIMD2(0.5, 0.5))),
               samplesOnlyOpaqueTexels: false)
    ])
    func testTheTexelsATriangleSamplesDecideWhetherItCutsOut(_ sample: Sample) {
        #expect(Coverage.samplesOnlyOpaqueTexels(of: mask(transparent: [sample.transparent]),
                                                 texcoords: sample.texcoords,
                                                 indices: sample.indices,
                                                 sampling: sample.sampling) == sample.samplesOnlyOpaqueTexels)
    }

    @Test
    func testBaseColorAlphaFactorCountsTowardTheCutoff() {
        var alpha = [UInt8](repeating: 255, count: 16)
        alpha[0] = 160
        let image = Coverage.ImageAlpha.varying(Coverage.AlphaPlane(width: 4, height: 4, alpha: alpha))
        func material(alphaFactor: Float) -> Coverage.Material {
            Coverage.Material(index: 0, imageIndex: 0, primitives: [], sampling: .init(),
                              alphaFactor: alphaFactor, cutoff: 0.5, animatesUV: true)
        }
        func decide(alphaFactor: Float) -> Bool {
            let material = material(alphaFactor: alphaFactor)
            return material.decide(material.maskRequest.map { image.mask(belowAlpha: $0.alphaThreshold) })
        }
        #expect(decide(alphaFactor: 1))
        // 160 / 255 × 0.7 < 0.5
        #expect(!decide(alphaFactor: 0.7))
        // A factor under the cutoff cuts the whole material out: nothing to decide by.
        #expect(material(alphaFactor: 0.4).maskRequest == nil)
        #expect(!decide(alphaFactor: 0.4))
    }

    @Test
    func testImageWithoutAlphaCutsNothingOut() {
        let mask = Coverage.ImageAlpha.opaque(width: 4, height: 4).mask(belowAlpha: 128)
        #expect(mask.bits.isEmpty)
        #expect(Coverage.samplesOnlyOpaqueTexels(of: mask,
                                                 texcoords: Self.topLeft,
                                                 indices: [0, 1, 2],
                                                 sampling: .init()) == true)
        let animated = Coverage.Material(index: 0, imageIndex: 0, primitives: [], sampling: .init(),
                                         alphaFactor: 1, cutoff: 0.5, animatesUV: true)
        #expect(animated.decide(mask))
        #expect(!animated.decide(self.mask(transparent: [(x: 3, y: 3)])))
    }

    @Test
    func testMaskReadsItsBitsRowsFromTheTopLowBitFirst() throws {
        let cut = mask(transparent: [(x: 1, y: 0), (x: 0, y: 3)])
        #expect(cut.bits == [0b0000_0010, 0b0001_0000])
        #expect(try #require(GLTFCutoutMask(width: 4, height: 4, bits: cut.bits)) == cut)
        #expect(try #require(GLTFCutoutMask(width: 4, height: 4, bits: [0, 0])).bits.isEmpty)
        #expect(GLTFCutoutMask(width: 4, height: 4, bits: [1]) == nil)
    }

#if canImport(CoreGraphics)
    @Test
    func testAlphaPlaneReadsTheImageAlphaRowsFromTheTop() throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        // Core Graphics draws from the bottom, so this clears the top-left texel.
        context.clear(CGRect(x: 0, y: 1, width: 1, height: 1))
        let image = try #require(context.makeImage())
        #expect(try plane(of: image).alpha == [0, 255, 255, 255])

        let opaque = try #require(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                                            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        guard case .opaque(2, 2) = try Coverage.ImageAlpha(try #require(opaque.makeImage())) else {
            Issue.record("an image without an alpha channel reads as varying")
            return
        }
    }

    /// The plane is read a few rows at a time, which has to read what one draw of the
    /// whole image does, however the image lays its alpha out.
    @Test
    func testAlphaPlaneReadsWhatOneDrawOfTheWholeImageReads() throws {
        let width = 37
        let height = 150
        var straight: [UInt8] = []
        var premultipliedBGRA: [UInt8] = []
        var deep: [UInt8] = []
        for y in 0..<height {
            for x in 0..<width {
                let alpha = UInt8((x * 7 + y * 13) % 256)
                straight += [UInt8((x * 31) % 256), UInt8((y * 17) % 256), 200, alpha]
                premultipliedBGRA += [alpha / 2, alpha / 3, alpha, alpha]
                let deepAlpha = UInt16((x * 997 + y * 4099) % 65536)
                deep += [0x34, 0x12, 0xCD, 0xAB, 0xFF, 0xFF, UInt8(deepAlpha & 0xFF), UInt8(deepAlpha >> 8)]
            }
        }
        let textures = try GLTFDocument(data: VRMSampleAsset.aliciaSolid.data)
        let images = [
            try image(width: width, height: height, bitsPerComponent: 8, bytes: straight,
                      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue)),
            try image(width: width, height: height, bitsPerComponent: 8, bytes: premultipliedBGRA,
                      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue).union(.byteOrder32Little)),
            try image(width: width, height: height, bitsPerComponent: 16, bytes: deep,
                      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue).union(.byteOrder16Little)),
            // A cut-out texture as a load decodes it.
            try textures.image(at: 3),
        ]
        for image in images {
            let whole = try alphaOfOneDraw(image)
            #expect(whole.contains { $0 != whole[0] })
            #expect(try plane(of: image).alpha == whole)
        }
    }

    private func plane(of image: CGImage) throws -> Coverage.AlphaPlane {
        guard case .varying(let plane) = try Coverage.ImageAlpha(image) else {
            throw CocoaError(.coderReadCorrupt)
        }
        return plane
    }

    @Test
    func testCancellingWhileAnImageIsReadCancelsTheDecision() async {
        let material = Coverage.Material(index: 0, imageIndex: 0, primitives: [], sampling: .init(),
                                         alphaFactor: 1, cutoff: 0.5, animatesUV: false)
        await #expect(throws: CancellationError.self) {
            try await Coverage.decide([material], image: { _ in throw CancellationError() })
        }
        await #expect(throws: CancellationError.self) {
            try await Coverage.decide([material], mask: { _ in throw CancellationError() })
        }
    }

    private func image(width: Int, height: Int, bitsPerComponent: Int, bytes: [UInt8],
                       bitmapInfo: CGBitmapInfo) throws -> CGImage {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        return try #require(CGImage(width: width, height: height, bitsPerComponent: bitsPerComponent,
                                    bitsPerPixel: bitsPerComponent * 4, bytesPerRow: bytes.count / height,
                                    space: space, bitmapInfo: bitmapInfo, provider: provider, decode: nil,
                                    shouldInterpolate: false, intent: .defaultIntent))
    }

    /// The alpha of every texel as one draw of the whole image leaves it, rows from the top.
    private func alphaOfOneDraw(_ image: CGImage) throws -> [UInt8] {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: space,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        var alpha = [UInt8](repeating: 0, count: image.width * image.height)
        for y in 0..<image.height {
            for x in 0..<image.width {
                alpha[y * image.width + x] = bytes[y * context.bytesPerRow + x * 4 + 3]
            }
        }
        return alpha
    }
#endif
}
