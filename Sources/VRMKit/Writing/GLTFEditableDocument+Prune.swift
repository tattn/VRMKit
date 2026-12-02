#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

extension GLTFEditableDocument {
    /// Removes everything the document no longer draws, such as what ``detachNode(at:)``
    /// left behind, and reports the BIN bytes reclaimed and where kept entries moved.
    ///
    /// A node something still names keeps its transform without its mesh, so a pruned
    /// detached subtree can no longer be drawn again with ``moveNode(at:to:)``. A document
    /// carrying an extension whose references this package cannot follow is refused.
    @discardableResult
    public mutating func prune() throws -> GLTFPruneResult {
        try validatePrunable()
        let compaction = GLTFCompaction(of: json, keeping: GLTFReachability.of(json))
        let (views, compacted) = try prunedBufferViews(compaction)

        var pruned = json
        for array in GLTFArray.allCases where array != .buffers && array != .bufferViews {
            let entries = json.objects(array)
            pruned[array] = Self.nonEmpty(compaction.kept(array).map {
                GLTFReferences.rewriting(entries[$0],
                                         of: array,
                                         drawing: array != .nodes || compaction.draws($0),
                                         with: compaction.map)
            })
        }
        pruned[.bufferViews] = Self.nonEmpty(views)
        pruned.withObject("extensions") { extensions in
            extensions.withObject(GLTFExtension.vrm0.rawValue) { compaction.filterMaterialProperties(of: &$0) }
            extensions = GLTFReferences.rewritingRootExtensions(extensions, with: compaction.map)
        }

        Self.undeclareUnusedMeshQuantization(in: &pruned)

        // Everything that could fail is behind us, so the document changes in one go.
        let reclaimed = binary.count - compacted.count
        binary = compacted
        json = pruned
        return GLTFPruneResult(reclaimedByteCount: reclaimed, moved: compaction.moved)
    }

    /// Stops declaring `KHR_mesh_quantization` once no attribute needs it, so a renderer
    /// without the extension can load what is left.
    private static func undeclareUnusedMeshQuantization(in json: inout JSONObject) {
        let name = GLTFExtension.meshQuantization.rawValue
        guard json.carriedExtensions().contains(name) else { return }
        let accessors = json.objects(.accessors)
        // Core glTF stores positions, normals, tangents and morph targets as floats, and texture
        // coordinates as floats or normalized unsigned integers.
        func needsExtension(_ attribute: String, _ index: Int) -> Bool {
            guard let accessor = accessors[safe: index], let componentType = accessor.int("componentType") else {
                return false
            }
            let isFloat = componentType == GLTF.Accessor.ComponentType.float.rawValue
            guard attribute.hasPrefix("TEXCOORD_") else { return !isFloat }
            let isUnsigned = componentType == GLTF.Accessor.ComponentType.unsignedByte.rawValue
                || componentType == GLTF.Accessor.ComponentType.unsignedShort.rawValue
            return !isFloat && !(isUnsigned && accessor["normalized"]?.boolValue == true)
        }
        let quantized: Set<String> = ["POSITION", "NORMAL", "TANGENT"]
        let isUsed = json.objects(.meshes).contains { mesh in
            mesh.objects("primitives").contains { primitive in
                let attributes = [primitive.object("attributes") ?? [:]] + primitive.objects("targets")
                return attributes.contains { attribute in
                    attribute.contains { key, value in
                        (quantized.contains(key) || key.hasPrefix("TEXCOORD_"))
                            && value.indexValue.map { needsExtension(key, $0) } == true
                    }
                }
            }
        }
        guard !isUsed else { return }
        for key in ["extensionsUsed", "extensionsRequired"] {
            let remaining = json.strings(key).filter { $0 != name }
            json[key] = remaining.isEmpty ? nil : .strings(remaining)
        }
    }

    /// glTF gives its top-level arrays a minimum of one entry.
    private static func nonEmpty(_ entries: [JSONObject]) -> JSONValue? {
        entries.isEmpty ? nil : .objects(entries)
    }

    /// Refuses what the walk cannot follow, since pruning would erase it.
    private func validatePrunable() throws {
        try GLTFReferences.validateIndices(of: json)
        let unsupported = json.carriedExtensions().subtracting(GLTFExtension.prunable)
        guard unsupported.isEmpty else {
            throw VRMError._notSupported(
                "the document carries \(unsupported.sorted().joined(separator: ", ")), "
                + "whose references pruning cannot follow"
            )
        }
        // A document naming no scene draws nothing, so it is refused rather than
        // emptied, unless `VRMC_vrm_animation` stands in for the scene.
        guard json.count(.scenes) != 0
            || json.count(.nodes) == 0
            || json.object("extensions")?[GLTFExtension.vrmAnimation.rawValue] != nil else {
            throw VRMError._notSupported(
                "the document holds \(json.count(.nodes)) nodes and names no scene, "
                + "so pruning cannot tell what it draws from what it has stopped drawing"
            )
        }
    }

    // MARK: - Compaction

    /// The buffer views that are still read, and the BIN buffer holding just
    /// their bytes.
    private func prunedBufferViews(_ compaction: GLTFCompaction) throws -> (views: [JSONObject], binary: Data) {
        let entries = json.objects(.bufferViews)
        let kept = compaction.kept(.bufferViews)
        var slices: [BinarySlice] = []
        for view in kept {
            if let slice = try binarySlice(of: entries[view], at: view, compressed: false) {
                slices.append(slice)
            }
            // A meshopt view carries a second slice, the compressed bytes its own
            // are the decoded fallback for.
            if let meshopt = entries[view].object("extensions")?.object(GLTFExtension.meshoptCompression.rawValue),
               let slice = try binarySlice(of: meshopt, at: view, compressed: true) {
                slices.append(slice)
            }
        }
        let (compacted, placements) = relocating(slices)
        let views = kept.map { view in
            Self.relocated(GLTFReferences.rewriting(entries[view], of: .bufferViews, with: compaction.map),
                           at: view,
                           to: placements)
        }
        return (views, compacted)
    }

    /// The range a buffer view, or the meshopt slice shaped like one, reads.
    private func binarySlice(of object: JSONObject, at view: Int, compressed: Bool) throws -> BinarySlice? {
        let offset = object.int("byteOffset") ?? 0
        let length = object.int("byteLength") ?? 0
        guard length > 0 else { return nil }
        let end = offset.addingReportingOverflow(length)
        guard offset >= 0, !end.overflow, end.partialValue <= binary.count else {
            throw VRMError._dataInconsistent(
                "buffer view \(view) (offset: \(offset), length: \(length)) overruns "
                + "the \(binary.count) byte buffer"
            )
        }
        return BinarySlice(key: BinarySliceKey(view: view, isCompressed: compressed),
                           start: offset,
                           length: length)
    }

    /// Lays the slices out from the start of the buffer and says where each landed.
    ///
    /// Slices that touch or overlap move together, so views over the same bytes go
    /// on sharing them. A cluster only moves earlier and only by a multiple of
    /// four, which keeps every view on the boundary its component type needs.
    private func relocating(_ slices: [BinarySlice]) -> (binary: Data, placements: [BinarySliceKey: Int]) {
        // Reserving the old buffer size would keep the memory prune just removed.
        var compacted = Data()
        var placements: [BinarySliceKey: Int] = [:]
        var clusterEnd = Int.min
        var shift = 0
        for slice in slices.sorted(by: { $0.start < $1.start }) {
            if slice.start > clusterEnd {
                let start = Self.offset(atLeast: compacted.count, onTheBoundaryOf: slice.start)
                compacted.append(contentsOf: repeatElement(0, count: start - compacted.count))
                shift = slice.start - start
                clusterEnd = slice.start
            }
            if slice.end > clusterEnd {
                let base = binary.startIndex
                compacted.append(binary[base + clusterEnd ..< base + slice.end])
                clusterEnd = slice.end
            }
            placements[slice.key] = slice.start - shift
        }
        return (compacted, placements)
    }

    /// The first offset at or after `offset` on the four byte boundary
    /// `original` sits on, which is never past `original` itself.
    private static func offset(atLeast offset: Int, onTheBoundaryOf original: Int) -> Int {
        offset + (((original - offset) % 4) + 4) % 4
    }

    private static func relocated(_ view: JSONObject,
                                  at index: Int,
                                  to placements: [BinarySliceKey: Int]) -> JSONObject {
        var view = view
        view.relocateSlice(to: placements[BinarySliceKey(view: index, isCompressed: false)])
        view.withObject("extensions") { extensions in
            extensions.withObject(GLTFExtension.meshoptCompression.rawValue) {
                $0.relocateSlice(to: placements[BinarySliceKey(view: index, isCompressed: true)])
            }
        }
        return view
    }
}

/// Where each kept entry lands once unused ones are taken out.
private struct GLTFCompaction {
    /// The old indices each array keeps, in order.
    private var keeping: [GLTFArray: [Int]] = [:]
    /// The new index of each old one, and no entry at all for what went.
    private(set) var moved: [GLTFArray: [Int: Int]] = [:]
    /// The nodes still drawn, which `.drawnSubject` references check rather than
    /// whether the node itself survived.
    private let drawn: Set<Int>

    init(of json: JSONObject, keeping reachability: GLTFReachability) {
        drawn = reachability.drawn
        // The one buffer a GLB holds is written from the BIN buffer's length
        // rather than indexed through this.
        for array in GLTFArray.allCases where array != .buffers {
            let kept = (0 ..< json.count(array)).filter { reachability.contains($0, in: array) }
            keeping[array] = kept
            moved[array] = Dictionary(uniqueKeysWithValues: kept.enumerated().map { ($1, $0) })
        }
    }

    func kept(_ array: GLTFArray) -> [Int] { keeping[array] ?? [] }

    /// Whether the node at an old index is one the scenes still reach.
    func draws(_ node: Int) -> Bool { drawn.contains(node) }

    /// Where a reference lands, or nothing when what it named is gone.
    var map: GLTFIndexMap {
        { [moved, drawn] array, index, kind in
            switch kind {
            case .drawnSubject: drawn.contains(index) ? moved[array]?[index] : nil
            case .hierarchy, .plain: moved[array]?[index]
            }
        }
    }

    /// VRM 0.x keeps a shading entry per material, in the same order, so the
    /// array is filtered alongside the materials rather than by a reference.
    func filterMaterialProperties(of vrm0: inout JSONObject) {
        guard vrm0["materialProperties"] != nil else { return }
        let properties = vrm0.objects("materialProperties")
        let kept = kept(.materials).compactMap { properties[safe: $0] }
        vrm0.set("materialProperties", kept.isEmpty ? nil : kept)
    }
}

/// One of the two slices of the BIN buffer a buffer view can hold bytes in: its
/// own, and the compressed one `EXT_meshopt_compression` adds to it.
private struct BinarySliceKey: Hashable {
    let view: Int
    let isCompressed: Bool
}

private struct BinarySlice {
    let key: BinarySliceKey
    let start: Int
    let length: Int
    var end: Int { start + length }
}

private extension JSONObject {
    /// Rewrites where a slice starts. One that did not move is left as it was
    /// written, so a document with nothing to reclaim comes out of ``prune()``
    /// unchanged.
    mutating func relocateSlice(to offset: Int?) {
        guard let offset else {
            removeValue(forKey: "byteOffset")
            return
        }
        guard offset != int("byteOffset") ?? 0 else { return }
        setNonZero("byteOffset", offset)
    }
}
