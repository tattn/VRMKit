#if canImport(RealityKit)
import CoreGraphics
import Foundation
import VRMKit
import VRMKitRuntime

@available(iOS 18.0, macOS 15.0, visionOS 2.0, *)
extension GLTFSceneBuilder {
    /// Whether the MASK material at `index` draws opaque: its base color alpha reaches the
    /// cutoff at every texel its triangles sample, so the cutout draw would discard
    /// nothing and only lose the GPU's rejection of hidden fragments.
    ///
    /// Decided once per document, off the actor by the prepare pass, or on the spot when asked
    /// before it. False for a material that is not MASK or that cannot be told.
    func drawsCutoutOpaque(materialIndex index: Int) -> Bool {
        if let decided = resources.cutoutsDrawnOpaque[index] { return decided }
        var decided = false
        if let material = try? cutoutCoverage(ofMaterialAt: index) {
            do {
                decided = material.decide(try material.maskRequest.map(cutoutMask))
            } catch {
                // An image that cannot be read leaves the material cut out.
            }
        }
        resources.cutoutsDrawnOpaque[index] = decided
        return decided
    }

    private func cutoutMask(_ request: GLTFCutoutCoverage.MaskRequest) throws -> GLTFCutoutMask {
        if let cached = resources.cutoutMasks[request] { return cached }
        let mask = try GLTFCutoutCoverage.ImageAlpha(image(withImageIndex: request.imageIndex))
            .mask(belowAlpha: request.alphaThreshold)
        resources.cutoutMasks[request] = mask
        return mask
    }

    /// Decides every drawn MASK material not yet decided, in parallel off the actor.
    func prepareCutoutCoverage() async throws {
        var materials: [GLTFCutoutCoverage.Material] = []
        for index in try drawnMaterialIndices().sorted() where resources.cutoutsDrawnOpaque[index] == nil {
            if let material = try cutoutCoverage(ofMaterialAt: index) {
                materials.append(material)
            } else {
                resources.cutoutsDrawnOpaque[index] = false
            }
        }
        let document = self.document
        let maxTextureDimension = resources.maxTextureDimension
        let decoded = DecodedImages(images: prepared.images)
        let missing = Set(materials.compactMap(\.maskRequest)).subtracting(resources.cutoutMasks.keys)
        // A build making no textures has decoded none, so the image is decoded here, as the
        // texture pass would have, and dropped once read.
        let read = try await GLTFCutoutCoverage.masks(missing, image: { index in
            try decoded.images[index] ?? Self.clamped(document.image(at: index), to: maxTextureDimension)
        })
        resources.cutoutMasks.merge(read) { _, read in read }
        let decided = try await GLTFCutoutCoverage.decide(materials, masks: resources.cutoutMasks)
        for (index, draws) in decided {
            resources.cutoutsDrawnOpaque[index] = draws
        }
    }

    /// Images handed to the tasks: immutable once decoded.
    private struct DecodedImages: @unchecked Sendable {
        let images: [Int: CGImage]
    }

    /// Nil for a material that is not MASK as authored.
    private func cutoutCoverage(ofMaterialAt index: Int) throws -> GLTFCutoutCoverage.Material? {
        try resources.reader().cutoutCoverage(ofMaterialAt: index, drawn: try drawnMeshes()) { key, nodeIndex in
            try assetMesh(key, nodeIndex: nodeIndex).mesh
        }
    }
}
#endif
