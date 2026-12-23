#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import SIMDCompat
import VRMKit

/// Whether a MASK material would ever discard a fragment, judged from the base color alpha
/// at every texel its triangles sample.
///
/// A fragment function that may discard keeps the GPU from rejecting hidden fragments before
/// shading them. Exporters mark whole models MASK while only the hair and lace are cut out,
/// so the rest can draw opaque. The triangles are rasterized in texel space rather than
/// reading the whole image, since an atlas shared with a cut-out part is transparent
/// outside this material's islands.
package enum GLTFCutoutCoverage {
    /// One image's alpha channel, a byte per texel, rows from the top.
    package struct AlphaPlane: Sendable {
        package let width: Int
        package let height: Int
        package let alpha: [UInt8]

        package init(width: Int, height: Int, alpha: [UInt8]) {
            precondition(alpha.count == width * height)
            self.width = width
            self.height = height
            self.alpha = alpha
        }
    }

    /// The base color alpha of an image.
    package enum ImageAlpha: Sendable {
        /// An image without an alpha channel.
        case opaque(width: Int, height: Int)
        case varying(AlphaPlane)

        /// The texels whose alpha falls below `threshold`.
        package func mask(belowAlpha threshold: Int) -> GLTFCutoutMask {
            switch self {
            case .opaque(let width, let height):
                GLTFCutoutMask(uncutWidth: width, height: height)
            case .varying(let plane):
                GLTFCutoutMask(width: plane.width, height: plane.height, alpha: plane.alpha, below: threshold)
            }
        }

#if canImport(CoreGraphics)
        /// How many rows of an image are drawn at a time. The alpha is a quarter of what is
        /// drawn, and a load reads several images at once, so drawing each whole would hold
        /// every one of them a second time.
        private static let rowsPerDraw = 64

        /// - Throws: when the alpha cannot be drawn out of the image, which tells nothing
        ///   about it.
        package init(_ image: CGImage) throws {
            switch image.alphaInfo {
            case .none, .noneSkipFirst, .noneSkipLast:
                self = .opaque(width: image.width, height: image.height)
                return
            case .first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly:
                break
            @unknown default:
                break
            }
            let width = image.width
            let height = image.height
            let rowsPerDraw = min(height, Self.rowsPerDraw)
            // Drawn as RGBA rather than alpha-only, which Core Graphics gives no color
            // space for; premultiplying leaves the alpha itself as written.
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: nil,
                                          width: width,
                                          height: rowsPerDraw,
                                          bitsPerComponent: 8,
                                          bytesPerRow: 0,
                                          space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let pixels = context.data else {
                throw VRMError._dataInconsistent("the alpha of a \(width)×\(height) image cannot be drawn")
            }
            let bytesPerRow = context.bytesPerRow
            var alpha = [UInt8](repeating: 0, count: width * height)
            let bytes = pixels.assumingMemoryBound(to: UInt8.self)
            for top in stride(from: 0, to: height, by: rowsPerDraw) {
                context.clear(CGRect(x: 0, y: 0, width: width, height: rowsPerDraw))
                // Core Graphics draws from the bottom, so this puts row `top` of the image
                // on the context's first row.
                context.draw(image, in: CGRect(x: 0, y: rowsPerDraw - height + top, width: width, height: height))
                for y in 0..<min(rowsPerDraw, height - top) {
                    let row = bytes + y * bytesPerRow
                    for x in 0..<width {
                        alpha[(top + y) * width + x] = row[x * 4 + 3]
                    }
                }
            }
            self = .varying(AlphaPlane(width: width, height: height, alpha: alpha))
        }
#endif
    }

    /// How a material reads its base color: the UV transform it applies and the sampler's
    /// wrapping, which decide which texels a triangle's UVs land on.
    package struct Sampling: Sendable {
        package var transform: GLTFUVTransform
        package var wrapS: GLTF.Sampler.Wrap
        package var wrapT: GLTF.Sampler.Wrap

        package init(transform: GLTFUVTransform = GLTFUVTransform(),
                     wrapS: GLTF.Sampler.Wrap = .REPEAT,
                     wrapT: GLTF.Sampler.Wrap = .REPEAT) {
            self.transform = transform
            self.wrapS = wrapS
            self.wrapT = wrapT
        }
    }

    /// One slot of a mesh a material draws. What the decision reads of it is gathered where
    /// the decision runs, since it walks every vertex and triangle of the slot.
    package struct Primitive: Sendable {
        let geometry: GLTFMeshGeometry
        let slot: Int

        package init(geometry: GLTFMeshGeometry, slot: Int) {
            self.geometry = geometry
            self.slot = slot
        }

        /// In glTF UV space, the top of the image at v = 0: the decoder flips V, and a shader
        /// flips it back before sampling.
        var texcoords: [SIMD2<Float>] {
            geometry.texcoords[geometry.slots[slot].vertexRange].map { SIMD2($0.x, 1 - $0.y) }
        }

        /// The slot's triangles, as indices into ``texcoords``.
        var indices: [UInt32] {
            let base = UInt32(geometry.slots[slot].vertexRange.lowerBound)
            return geometry.triangleIndices(ofSlot: slot).map { $0 - base }
        }
    }

    /// What deciding one MASK material reads, gathered so the decision can run on any thread.
    package struct Material: Sendable {
        package let index: Int
        /// The base color image, or nil for a material with no base color texture.
        package let imageIndex: Int?
        let primitives: [Primitive]
        let sampling: Sampling
        /// Nil when the base color factor alone cuts everything out, which only the cutout draw honors.
        let alphaThreshold: Int?
        /// A material scrolling or rotating its UVs samples the whole image over time.
        let animatesUV: Bool

        package init(index: Int, imageIndex: Int?, primitives: [Primitive], sampling: Sampling,
                     alphaFactor: Float, cutoff: Float, animatesUV: Bool) {
            self.index = index
            self.imageIndex = imageIndex
            self.primitives = primitives
            self.sampling = sampling
            alphaThreshold = GLTFCutoutCoverage.threshold(cutoff: cutoff, alphaFactor: alphaFactor)
            self.animatesUV = animatesUV
        }

        /// The mask deciding reads, or nil when none can cut a texel out: no image, or a cutoff
        /// no alpha falls below.
        package var maskRequest: MaskRequest? {
            guard let imageIndex, let alphaThreshold, alphaThreshold > 0 else { return nil }
            return MaskRequest(imageIndex: imageIndex, alphaThreshold: alphaThreshold)
        }

        /// Whether the material draws opaque.
        ///
        /// - Parameter mask: The base color image's mask at ``maskRequest``, nil when it asks for none.
        package func decide(_ mask: GLTFCutoutMask?) -> Bool {
            guard alphaThreshold != nil else { return false }
            if animatesUV {
                return mask?.cutsAnything != true
            }
            guard !primitives.isEmpty else { return false }
            return primitives.allSatisfy {
                GLTFCutoutCoverage.samplesOnlyOpaqueTexels(of: mask,
                                                           texcoords: $0.texcoords,
                                                           indices: $0.indices,
                                                           sampling: sampling) == true
            }
        }
    }

    /// One image's texels below one alpha threshold.
    package struct MaskRequest: Hashable, Sendable {
        package let imageIndex: Int
        package let alphaThreshold: Int

        package init(imageIndex: Int, alphaThreshold: Int) {
            self.imageIndex = imageIndex
            self.alphaThreshold = alphaThreshold
        }
    }

#if canImport(CoreGraphics)
    /// Which of `materials` draw opaque, by material index, decided in parallel. An image
    /// shared by several materials is decoded once. A material whose image cannot be read stays
    /// cut out: the read is not failed over it, and whoever draws the image decides what an
    /// unreadable one means.
    ///
    /// - Parameter image: The image at an index, called off the caller's actor.
    package static func decide(_ materials: [Material],
                               image: @escaping @Sendable (Int) throws -> CGImage) async throws -> [Int: Bool] {
        try await decide(materials, masks: masks(Set(materials.compactMap(\.maskRequest)), image: image))
    }

    /// The masks `requests` ask for, read in parallel. An image asked for at several thresholds
    /// is decoded once, and one that cannot be read has no mask.
    ///
    /// - Parameter image: The image at an index, called off the caller's actor.
    package static func masks(_ requests: Set<MaskRequest>,
                              image: @escaping @Sendable (Int) throws -> CGImage) async throws -> [MaskRequest: GLTFCutoutMask] {
        try await withThrowingTaskGroup(of: [MaskRequest: GLTFCutoutMask].self) { group in
            for (imageIndex, requests) in Dictionary(grouping: requests, by: \.imageIndex) {
                group.addTask {
                    try Task.checkCancellation()
                    do {
                        let alpha = try ImageAlpha(image(imageIndex))
                        return Dictionary(uniqueKeysWithValues: requests.map { ($0, alpha.mask(belowAlpha: $0.alphaThreshold)) })
                    } catch let cancellation as CancellationError {
                        throw cancellation
                    } catch {
                        return [:]
                    }
                }
            }
            return try await group.reduce(into: [:]) { $0.merge($1) { mask, _ in mask } }
        }
    }
#endif

    /// Which of `materials` draw opaque, by material index, decided in parallel. Each mask is
    /// asked for once. A material whose mask `mask` throws for stays cut out, and the read is
    /// not failed over it.
    ///
    /// - Parameter mask: Called off the caller's actor.
    package static func decide(_ materials: [Material],
                               mask: @escaping @Sendable (MaskRequest) async throws -> GLTFCutoutMask) async throws -> [Int: Bool] {
        guard !materials.isEmpty else { return [:] }
        // Missing a mask that cannot be read.
        let masks = try await withThrowingTaskGroup(of: (MaskRequest, GLTFCutoutMask?).self) { group in
            for request in Set(materials.compactMap(\.maskRequest)) {
                group.addTask {
                    try Task.checkCancellation()
                    do {
                        // Awaited before the tuple is built: awaiting inside it lost the
                        // request in a release build, filing every mask under one request.
                        let read = try await mask(request)
                        return (request, read)
                    } catch let cancellation as CancellationError {
                        throw cancellation
                    } catch {
                        return (request, nil)
                    }
                }
            }
            var masks: [MaskRequest: GLTFCutoutMask] = [:]
            for try await (request, mask) in group {
                masks[request] = mask
            }
            return masks
        }
        return try await decide(materials, masks: masks)
    }

    /// Which of `materials` draw opaque, by material index, decided in parallel. A material whose
    /// mask is missing stays cut out.
    package static func decide(_ materials: [Material],
                               masks: [MaskRequest: GLTFCutoutMask]) async throws -> [Int: Bool] {
        try await withThrowingTaskGroup(of: (Int, Bool).self) { group in
            for material in materials {
                let mask = material.maskRequest.map { masks[$0] }
                group.addTask {
                    try Task.checkCancellation()
                    switch mask {
                    case .none:
                        return (material.index, material.decide(nil))
                    case .some(.some(let mask)):
                        return (material.index, material.decide(mask))
                    case .some(.none):
                        return (material.index, false)
                    }
                }
            }
            var decided: [Int: Bool] = [:]
            for try await (index, draws) in group {
                decided[index] = draws
            }
            return decided
        }
    }

    /// Whether no texel whose center the triangles cover is cut out.
    ///
    /// - Parameter mask: Nil for an image that cuts no texel out.
    /// - Returns: Nil when there are no triangles to tell by.
    package static func samplesOnlyOpaqueTexels(of mask: GLTFCutoutMask?,
                                                texcoords: [SIMD2<Float>],
                                                indices: [UInt32],
                                                sampling: Sampling) -> Bool? {
        guard indices.count >= 3 else { return nil }
        guard let mask, mask.cutsAnything else { return true }
        let transform = sampling.transform
        let rotation = (cos: cos(transform.rotation), sin: sin(transform.rotation))
        let size = SIMD2<Float>(Float(mask.width), Float(mask.height))
        func texel(_ uv: SIMD2<Float>) -> SIMD2<Float> {
            // KHR_texture_transform: rotate, scale, then offset, as the shader does.
            let rotated = SIMD2<Float>(rotation.cos * uv.x + rotation.sin * uv.y,
                                       -rotation.sin * uv.x + rotation.cos * uv.y)
            return (rotated * transform.scale + transform.offset) * size
        }
        let triangleCount = indices.count / 3
        for triangle in 0..<triangleCount {
            let a = texel(texcoords[Int(indices[triangle * 3])])
            let b = texel(texcoords[Int(indices[triangle * 3 + 1])])
            let c = texel(texcoords[Int(indices[triangle * 3 + 2])])
            guard a.x.isFinite, a.y.isFinite, b.x.isFinite, b.y.isFinite, c.x.isFinite, c.y.isFinite else { continue }
            if !coversOnlyOpaqueTexels(mask, a, b, c, sampling: sampling) {
                return false
            }
        }
        return true
    }

    /// The texel alpha below which a sample is cut out, in the image's 8-bit scale:
    /// `alpha * alphaFactor < cutoff` ⇔ `alpha < cutoff / alphaFactor`. Texel alpha is 8-bit, so
    /// this compares at that precision rather than in floats. Nil when the factor alone cuts
    /// everything out.
    package static func threshold(cutoff: Float, alphaFactor: Float) -> Int? {
        guard alphaFactor >= cutoff else { return nil }
        guard alphaFactor > 0 else { return 0 }
        return Int((cutoff / alphaFactor * 255).rounded(.up))
    }

    /// Walks the texels whose centers lie in the triangle row by row rather than its bounding
    /// box, keeping a long thin triangle such as a hair strip to the texels it covers.
    private static func coversOnlyOpaqueTexels(_ mask: GLTFCutoutMask,
                                               _ a: SIMD2<Float>,
                                               _ b: SIMD2<Float>,
                                               _ c: SIMD2<Float>,
                                               sampling: Sampling) -> Bool {
        let minY = Int(floor(min(a.y, b.y, c.y)))
        let maxY = Int(ceil(max(a.y, b.y, c.y)))
        // A triangle spanning the image many times over samples it whole.
        guard maxY - minY <= mask.height * 4, max(a.x, b.x, c.x) - min(a.x, b.x, c.x) <= Float(mask.width * 4) else {
            return !mask.cutsAnything
        }
        let edges = [(a, b), (b, c), (c, a)]
        for y in minY..<maxY {
            let py = Float(y) + 0.5
            var left = Float.infinity
            var right = -Float.infinity
            for (start, end) in edges {
                // An edge crosses the row when the row's center lies between its ends;
                // one end exactly on it counts once, on the lower side.
                guard (start.y <= py) != (end.y <= py) else { continue }
                let x = start.x + (py - start.y) / (end.y - start.y) * (end.x - start.x)
                left = min(left, x)
                right = max(right, x)
            }
            guard left <= right, let row = wrapped(y, mask.height, sampling.wrapT) else { continue }
            // Texels whose centers lie in [left, right].
            let firstX = Int((left - 0.5).rounded(.up))
            let lastX = Int((right - 0.5).rounded(.down))
            guard firstX <= lastX else { continue }
            for x in firstX...lastX {
                guard let column = wrapped(x, mask.width, sampling.wrapS) else { continue }
                if mask.isCut(column: column, row: row) { return false }
            }
        }
        return true
    }

    private static func wrapped(_ value: Int, _ extent: Int, _ wrap: GLTF.Sampler.Wrap) -> Int? {
        switch wrap {
        case .REPEAT:
            let remainder = value % extent
            return remainder < 0 ? remainder + extent : remainder
        case .CLAMP_TO_EDGE:
            return min(max(value, 0), extent - 1)
        case .MIRRORED_REPEAT:
            let period = extent * 2
            var remainder = value % period
            if remainder < 0 { remainder += period }
            return remainder < extent ? remainder : period - 1 - remainder
        }
    }
}
