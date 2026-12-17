#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import VRMKit

/// How a read tells the MASK materials that discard nothing, which draw OPAQUE
/// (``GLTFMaterialData/resolvedAlphaMode``). Telling reads which texels of each such material's
/// base color image its cutoff discards (``GLTFCutoutMask``).
public enum GLTFCutoutCoverageSource: Sendable {
    /// Tells none, so every MASK material stays cut out. For a reader that never draws the model.
    case none
    /// Decodes the base color images. Where Core Graphics is missing, none decodes and every
    /// MASK material stays cut out.
    case decodingImages
    /// Asks the closure for each mask. A caller that holds the masks elsewhere, such as kept
    /// from an earlier read of the same image, skips decoding it. The materials whose mask it
    /// throws for stay cut out.
    case masks(@Sendable (GLTFCutoutMaskRequest) async throws -> GLTFCutoutMask)
}

/// The mask of one base color image that a read asks a ``GLTFCutoutCoverageSource/masks(_:)``
/// source for.
public struct GLTFCutoutMaskRequest: Sendable {
    public let image: GLTFImageSource
    /// The texels whose 8-bit alpha falls below this, from 1 to 255, are cut out: the material's
    /// cutoff over its base color factor's alpha. Materials cutting the same image at different
    /// cutoffs ask for a mask each.
    public let alphaThreshold: Int
    private let document: GLTFDocument

    package init(imageIndex: Int, alphaThreshold: Int, document: GLTFDocument) {
        image = GLTFImageSource(index: imageIndex, document: document)
        self.alphaThreshold = alphaThreshold
        self.document = document
    }

#if canImport(CoreGraphics)
    /// The mask read from the image decoded, as ``GLTFCutoutCoverageSource/decodingImages`` reads it.
    ///
    /// - Throws: when the image cannot be decoded.
    public func decodingImage() throws -> GLTFCutoutMask {
        try GLTFCutoutCoverage.ImageAlpha(document.image(at: image.index)).mask(belowAlpha: alphaThreshold)
    }
#endif
}

/// The texels of an image that a MASK material's cutoff discards.
public struct GLTFCutoutMask: Sendable, Equatable {
    public let width: Int
    public let height: Int
    /// A bit per texel, set where the texel is cut out: rows from the top, and in each byte the
    /// low bit first. Empty when no texel is cut out.
    public let bits: [UInt8]

    /// Nil when `bits` holds neither a bit per texel nor nothing.
    public init?(width: Int, height: Int, bits: [UInt8]) {
        guard width > 0, height > 0, bits.isEmpty || bits.count == Self.byteCount(width: width, height: height) else {
            return nil
        }
        self.init(checkedWidth: width, height: height, bits: bits)
    }

    private init(checkedWidth width: Int, height: Int, bits: [UInt8]) {
        self.width = width
        self.height = height
        self.bits = bits.contains { $0 != 0 } ? bits : []
    }

    /// `alpha` is a byte per texel, rows from the top.
    init(width: Int, height: Int, alpha: [UInt8], below threshold: Int) {
        let bits = [UInt8](unsafeUninitializedCapacity: Self.byteCount(width: width, height: height)) { bits, count in
            alpha.withUnsafeBufferPointer { alpha in
                for byteIndex in bits.indices {
                    let first = byteIndex << 3
                    var byte: UInt8 = 0
                    for bit in 0..<min(8, alpha.count - first) where Int(alpha[first + bit]) < threshold {
                        byte |= 1 << UInt8(bit)
                    }
                    bits[byteIndex] = byte
                }
            }
            count = bits.count
        }
        self.init(checkedWidth: width, height: height, bits: bits)
    }

    /// An image of no texel cut out.
    init(uncutWidth width: Int, height: Int) {
        self.init(checkedWidth: width, height: height, bits: [])
    }

    var cutsAnything: Bool { !bits.isEmpty }

    func isCut(column: Int, row: Int) -> Bool {
        let index = row * width + column
        return bits[index >> 3] & 1 << UInt8(index & 7) != 0
    }

    private static func byteCount(width: Int, height: Int) -> Int {
        (width * height + 7) / 8
    }
}
