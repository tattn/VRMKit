#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import SIMDCompat

/// The humanoid skeleton ``GLTFEditableDocument/addRestSkeleton(of:)`` copied into a
/// document: the node each bone became, and the node they all hang under.
public struct GLTFRestSkeleton: Sendable {
    public let root: GLTFNodeIndex
    public let bones: [HumanoidBone: GLTFNodeIndex]
}

extension GLTFEditableDocument {
    static let writableAnimationSpecVersion = VRMAnimation.releasedSpecVersion

    /// Copies the rest skeleton of `vrm` as plain nodes: every humanoid bone and the
    /// nodes above it, with their names and local transforms, but no meshes, skins or
    /// extensions.
    ///
    /// A `.vrma` faces +Z like VRM 1.0, so a 0.x model's skeleton is turned half a circle
    /// about Y at the added root node. The bones' local transforms are untouched, so a
    /// rotation read off a bone of the model writes straight into a track of the copy.
    @discardableResult
    public mutating func addRestSkeleton(of vrm: VRM) throws -> GLTFRestSkeleton {
        let gltf = vrm.document.gltf
        let nodes = gltf.nodes
        let hierarchy = try GLTFNodeHierarchy(nodes: nodes)
        let boneNodes = vrm.boneNodes
        guard let hips = boneNodes[.hips], nodes.indices.contains(hips) else {
            throw VRMError._dataInconsistent("the humanoid rig names no hips node")
        }
        for (bone, node) in boneNodes where !nodes.indices.contains(node) {
            throw VRMError._dataInconsistent("the humanoid rig maps \(bone.rawValue) to node \(node), which does not exist")
        }

        let kept = Set(boneNodes.values.flatMap(hierarchy.lineage(of:)))
        let facing = vrm.forwardDirection.z < 0
            ? simd_quatf(angle: .pi, axis: SIMD3<Float>(0, 1, 0))
            : quat_identity_float

        return try atomically { document in
            let root = try document.addNode(name: vrm.name ?? "root",
                                            transform: GLTFNodeTransform(rotation: facing))
            var copied: [Int: GLTFNodeIndex] = [:]
            // Parents first, in the model's node order.
            func copy(_ index: Int) throws -> GLTFNodeIndex {
                if let existing = copied[index] { return existing }
                let parent = try hierarchy.parent(at: index).map(copy) ?? root
                let node = nodes[index]
                let copy = try document.addNode(name: node.name,
                                                parent: parent,
                                                transform: GLTFNodeTransform(node: node))
                copied[index] = copy
                return copy
            }
            for index in nodes.indices where kept.contains(index) {
                _ = try copy(index)
            }
            return GLTFRestSkeleton(root: root, bones: boneNodes.compactMapValues { copied[$0] })
        }
    }

    /// Declares the document a VRM animation whose humanoid bones are the nodes given.
    /// `hips` is required.
    ///
    /// Adds `VRMC_vrm_animation`, or replaces only its humanoid when present.
    public mutating func setVRMAnimationHumanoid(_ bones: [HumanoidBone: GLTFNodeIndex]) throws {
        guard bones[.hips] != nil else {
            throw VRMError._invalidArgument("a VRM animation's humanoid needs a hips bone")
        }
        for (bone, node) in bones {
            do {
                try requireNode(at: node.rawValue)
            } catch {
                throw VRMError._invalidArgument("\(bone.rawValue) is mapped to \(node), which does not exist")
            }
        }
        if let existing = try rootExtensionObject(GLTFExtension.vrmAnimation.rawValue),
           existing["specVersion"] != nil {
            try requireWritableSpecVersion(of: existing, named: GLTFExtension.vrmAnimation.rawValue)
        }

        let humanBones = bones.reduce(into: JSONObject()) { object, entry in
            object[entry.key.rawValue] = ["node": .int(entry.value.rawValue)]
        }
        try updateRootExtension(GLTFExtension.vrmAnimation.rawValue) { extensionObject in
            extensionObject["specVersion"] = .string(Self.writableAnimationSpecVersion)
            extensionObject["humanoid"] = ["humanBones": .object(humanBones)]
        }
    }
}

/// The nodes a `.vrma` carries expression weights on, keyed by VRM 1.0 preset name or
/// custom expression name.
public struct GLTFExpressionNodes: Sendable {
    public let preset: [String: GLTFNodeIndex]
    public let custom: [String: GLTFNodeIndex]

    public init(preset: [String: GLTFNodeIndex], custom: [String: GLTFNodeIndex]) {
        self.preset = preset
        self.custom = custom
    }
}

extension GLTFEditableDocument {
    /// Adds a scene root node named after each expression, presets first; a track on its
    /// translation X carries the weight. An empty or duplicate name is refused and
    /// nothing is added.
    ///
    /// The nodes stand alone because UniVRM drops every scene root but the first and
    /// removes the nodes expression channels name, which would leave a parent naming
    /// nodes that are gone. For the same reason, add them after the skeleton and write
    /// their tracks last and in this order.
    public mutating func addExpressionNodes(preset: [String], custom: [String]) throws -> GLTFExpressionNodes {
        try Self.validateExpressionNames(preset: preset, custom: custom)
        return try atomically { document in
            func add(_ names: [String]) throws -> [String: GLTFNodeIndex] {
                try names.reduce(into: [:]) { nodes, name in
                    nodes[name] = try document.addNode(name: name)
                }
            }
            return GLTFExpressionNodes(preset: try add(preset), custom: try add(custom))
        }
    }

    /// Declares the nodes whose translation X carries each expression's weight.
    ///
    /// Adds `VRMC_vrm_animation`, or replaces only its `expressions` when present.
    public mutating func setVRMAnimationExpressions(_ nodes: GLTFExpressionNodes) throws {
        try Self.validateExpressionNames(preset: Array(nodes.preset.keys), custom: Array(nodes.custom.keys))
        for (name, node) in nodes.preset.merging(nodes.custom, uniquingKeysWith: { first, _ in first }) {
            do {
                try requireNode(at: node.rawValue)
            } catch {
                throw VRMError._invalidArgument("expression \(name) is mapped to \(node), which does not exist")
            }
        }
        if let existing = try rootExtensionObject(GLTFExtension.vrmAnimation.rawValue),
           existing["specVersion"] != nil {
            try requireWritableSpecVersion(of: existing, named: GLTFExtension.vrmAnimation.rawValue)
        }

        func object(_ nodes: [String: GLTFNodeIndex]) -> JSONObject {
            nodes.reduce(into: JSONObject()) { object, entry in
                object[entry.key] = ["node": .int(entry.value.rawValue)]
            }
        }
        var expressions = JSONObject()
        if !nodes.preset.isEmpty { expressions["preset"] = .object(object(nodes.preset)) }
        if !nodes.custom.isEmpty { expressions["custom"] = .object(object(nodes.custom)) }
        try updateRootExtension(GLTFExtension.vrmAnimation.rawValue) { extensionObject in
            extensionObject["specVersion"] = .string(Self.writableAnimationSpecVersion)
            extensionObject["expressions"] = .object(expressions)
        }
    }

    private static func validateExpressionNames(preset: [String], custom: [String]) throws {
        var seen = Set<String>()
        for name in preset + custom {
            guard !name.isEmpty else {
                throw VRMError._invalidArgument("an expression cannot be named by the empty string")
            }
            guard seen.insert(name).inserted else {
                throw VRMError._invalidArgument("expression \(name) is named more than once")
            }
        }
    }
}
