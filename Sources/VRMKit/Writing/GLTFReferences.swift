#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// How a reference holds its entry, which decides whether the entry outlives
/// what draws it.
enum GLTFReferenceKind {
    /// A scene's `nodes` or a node's `children`: the hierarchy a renderer draws.
    case hierarchy
    /// Names an entry for itself, like a skin's joints or a mesh's material.
    case plain
    /// Names a node for what it draws, like a VRM 1.0 morph bind, a first-person
    /// annotation or an animation target. It goes when the drawing does.
    case drawnSubject
}

/// The index to write in place of one the document holds, or nil when what it
/// named is gone.
typealias GLTFIndexMap = (GLTFArray, Int, GLTFReferenceKind) -> Int?

/// Every index a glTF or VRM document holds into its top-level arrays, in one
/// place so merging, pruning and reachability agree on what a reference is.
///
/// A buffer view's `buffer` is not here: both editing paths put every view on
/// the GLB's single buffer and rebase it by byte offset.
enum GLTFReferences {
    /// Rewrites the references one entry of `array` holds. A node the scenes no
    /// longer reach is `drawing: false`, and keeps its transform alone.
    static func rewriting(_ entry: JSONObject,
                          of array: GLTFArray,
                          drawing: Bool = true,
                          with map: GLTFIndexMap) -> JSONObject {
        switch array {
        case .scenes: scene(entry, map)
        case .nodes: node(entry, drawing: drawing, map)
        case .meshes: mesh(entry, map)
        case .skins: skin(entry, map)
        case .materials: material(entry, map)
        case .textures: texture(entry, map)
        case .images: image(entry, map)
        case .accessors: accessor(entry, map)
        case .animations: animation(entry, map)
        // Buffers, buffer views, cameras and samplers name nothing.
        default: entry
        }
    }

    // MARK: - glTF

    private static func scene(_ scene: JSONObject, _ map: GLTFIndexMap) -> JSONObject {
        var scene = scene
        scene.mapIndices("nodes", to: .nodes, as: .hierarchy, map)
        return scene
    }

    private static func node(_ node: JSONObject, drawing: Bool, _ map: GLTFIndexMap) -> JSONObject {
        var node = node
        if drawing {
            node.mapIndices("children", to: .nodes, as: .hierarchy, map)
            node.mapIndex("mesh", to: .meshes, map)
            node.mapIndex("skin", to: .skins, map)
            node.mapIndex("camera", to: .cameras, map)
            node.withObject("extensions") { extensions in
                extensions.withObject(GLTFExtension.meshGPUInstancing.rawValue) {
                    $0.withObject("attributes") { $0.mapIndexValues(to: .accessors, map) }
                }
                extensions.removeEmpty(GLTFExtension.meshGPUInstancing.rawValue, keyedBy: "attributes")
            }
        } else {
            for key in ["children", "mesh", "skin", "camera", "weights"] {
                node.removeValue(forKey: key)
            }
            node.withObject("extensions") {
                $0.removeValue(forKey: GLTFExtension.meshGPUInstancing.rawValue)
            }
        }
        // A constraint keeps driving this node whether or not either node is drawn.
        node.withObject("extensions") { extensions in
            extensions.withObject(GLTFExtension.nodeConstraint.rawValue) { constraint in
                constraint.withObject("constraint") { sources in
                    for key in Array(sources.keys) {
                        sources.withObject(key) { $0.mapIndex("source", to: .nodes, map) }
                    }
                }
            }
        }
        node.removeEmpty("extensions")
        return node
    }

    private static func mesh(_ mesh: JSONObject, _ map: GLTFIndexMap) -> JSONObject {
        var mesh = mesh
        mesh.mapObjects("primitives") { primitive in
            var primitive = primitive
            primitive.withObject("attributes") { $0.mapIndexValues(to: .accessors, map) }
            primitive.mapIndex("indices", to: .accessors, map)
            primitive.mapIndex("material", to: .materials, map)
            if primitive["targets"] != nil {
                primitive.mapObjects("targets") { target in
                    var target = target
                    target.mapIndexValues(to: .accessors, map)
                    return target
                }
            }
            primitive.withObject("extensions") { extensions in
                // Draco keeps the primitive in a view of its own, which its attributes
                // index into rather than the accessors.
                extensions.withObject(GLTFExtension.dracoMeshCompression.rawValue) {
                    $0.mapIndex("bufferView", to: .bufferViews, map)
                }
                extensions.withObject(GLTFExtension.materialsVariants.rawValue) {
                    $0.compactMapObjects("mappings") { $0.mappingSurviving("material", to: .materials, map) }
                }
                extensions.removeEmpty(GLTFExtension.materialsVariants.rawValue, keyedBy: "mappings")
            }
            return primitive
        }
        return mesh
    }

    private static func skin(_ skin: JSONObject, _ map: GLTFIndexMap) -> JSONObject {
        var skin = skin
        skin.mapIndex("inverseBindMatrices", to: .accessors, map)
        skin.mapIndex("skeleton", to: .nodes, map)
        skin.mapIndices("joints", to: .nodes, map)
        return skin
    }

    private static func material(_ material: JSONObject, _ map: GLTFIndexMap) -> JSONObject {
        var material = material
        material.mapTextureSlots(map)
        material.withObject("pbrMetallicRoughness") { $0.mapTextureSlots(map) }
        material.withObject("extensions") { extensions in
            for key in Array(extensions.keys) {
                extensions.withObject(key) { $0.mapTextureSlots(map) }
            }
        }
        return material
    }

    private static func texture(_ texture: JSONObject, _ map: GLTFIndexMap) -> JSONObject {
        var texture = texture
        texture.mapIndex("source", to: .images, map)
        texture.mapIndex("sampler", to: .samplers, map)
        texture.withObject("extensions") { extensions in
            for name in [GLTFExtension.textureBasisu, .textureWebP] {
                extensions.withObject(name.rawValue) { $0.mapIndex("source", to: .images, map) }
            }
        }
        return texture
    }

    private static func image(_ image: JSONObject, _ map: GLTFIndexMap) -> JSONObject {
        var image = image
        image.mapIndex("bufferView", to: .bufferViews, map)
        return image
    }

    private static func accessor(_ accessor: JSONObject, _ map: GLTFIndexMap) -> JSONObject {
        var accessor = accessor
        accessor.mapIndex("bufferView", to: .bufferViews, map)
        accessor.withObject("sparse") { sparse in
            sparse.withObject("indices") { $0.mapIndex("bufferView", to: .bufferViews, map) }
            sparse.withObject("values") { $0.mapIndex("bufferView", to: .bufferViews, map) }
        }
        return accessor
    }

    /// An animation's samplers are indexed by its channels alone, so they are
    /// compacted here rather than through the document's arrays.
    private static func animation(_ animation: JSONObject, _ map: GLTFIndexMap) -> JSONObject {
        var animation = animation
        let samplers = animation.objects("samplers")
        var kept: [Int] = []
        var moved: [Int: Int] = [:]
        animation.compactMapObjects("channels") { channel in
            var channel = channel
            var drives = true
            channel.withObject("target") { target in
                drives = target.mapsSurviving("node", to: .nodes, as: .drawnSubject, map)
            }
            guard drives, let sampler = channel.index("sampler"), samplers.indices.contains(sampler) else {
                return nil
            }
            if moved[sampler] == nil {
                moved[sampler] = kept.count
                kept.append(sampler)
            }
            channel.set("sampler", moved[sampler])
            return channel
        }
        guard animation["channels"] != nil else { return animation }
        animation.set("samplers", kept.map { index in
            var sampler = samplers[index]
            sampler.mapIndex("input", to: .accessors, map)
            sampler.mapIndex("output", to: .accessors, map)
            return sampler
        })
        return animation
    }

    // MARK: - VRM

    /// Rewrites what the root VRM extensions name, dropping any binding whose
    /// subject is gone.
    static func rewritingRootExtensions(_ extensions: JSONObject, with map: GLTFIndexMap) -> JSONObject {
        var extensions = extensions
        extensions.withObject(GLTFExtension.vrm0.rawValue) { $0 = vrm0($0, map) }
        extensions.withObject(GLTFExtension.vrm1.rawValue) { $0 = vrm1($0, map) }
        extensions.withObject(GLTFExtension.springBone.rawValue) { $0 = springBone($0, map) }
        extensions.withObject(GLTFExtension.vrmAnimation.rawValue) { $0 = vrmAnimation($0, map) }
        return extensions
    }

    private static func vrm0(_ vrm: JSONObject, _ map: GLTFIndexMap) -> JSONObject {
        var vrm = vrm
        vrm.withObject("meta") { $0.mapIndex("texture", to: .textures, map) }
        // VRM 0.x keeps a material's MToon textures in its own entry beside
        // the material, one slot per Unity property.
        vrm.mapObjects("materialProperties") { property in
            var property = property
            property.withObject("textureProperties") { $0.mapIndexValues(to: .textures, map) }
            return property
        }
        vrm.withObject("humanoid") { humanoid in
            // Some exporters key the bones by name, the way VRM 1.0 writes them.
            if humanoid["humanBones"]?.objectValue != nil {
                humanoid.withObject("humanBones") { mapNamedBones(&$0, map) }
            } else {
                humanoid.mapObjects("humanBones") { $0.mapping("node", to: .nodes, map) }
            }
        }
        vrm.withObject("blendShapeMaster") {
            $0.mapObjects("blendShapeGroups") { group in
                var group = group
                group.compactMapObjects("binds") { $0.mappingSurviving("mesh", to: .meshes, map) }
                return group
            }
        }
        vrm.withObject("firstPerson") { firstPerson in
            firstPerson.mapIndex("firstPersonBone", to: .nodes, map)
            firstPerson.compactMapObjects("meshAnnotations") { $0.mappingSurviving("mesh", to: .meshes, map) }
        }
        vrm.withObject("secondaryAnimation") { secondary in
            secondary.mapObjects("boneGroups") { group in
                var group = group
                group.mapIndices("bones", to: .nodes, map)
                group.mapIndex("center", to: .nodes, map)
                return group
            }
            secondary.mapObjects("colliderGroups") { $0.mapping("node", to: .nodes, map) }
        }
        return vrm
    }

    private static func vrm1(_ vrm: JSONObject, _ map: GLTFIndexMap) -> JSONObject {
        var vrm = vrm
        vrm.withObject("meta") { $0.mapIndex("thumbnailImage", to: .images, map) }
        vrm.withObject("humanoid") {
            $0.withObject("humanBones") { mapNamedBones(&$0, map) }
        }
        vrm.withObject("firstPerson") {
            $0.compactMapObjects("meshAnnotations") {
                $0.mappingSurviving("node", to: .nodes, as: .drawnSubject, map)
            }
        }
        vrm.withObject("expressions") { expressions in
            for group in ["preset", "custom"] {
                expressions.withObject(group) { expressions in
                    for key in Array(expressions.keys) {
                        expressions.withObject(key) { $0 = vrm1Expression($0, map) }
                    }
                }
            }
        }
        return vrm
    }

    private static func mapNamedBones(_ bones: inout JSONObject, _ map: GLTFIndexMap) {
        for key in Array(bones.keys) {
            bones.withObject(key) { $0.mapIndex("node", to: .nodes, map) }
        }
    }

    private static func vrm1Expression(_ expression: JSONObject, _ map: GLTFIndexMap) -> JSONObject {
        var expression = expression
        expression.compactMapObjects("morphTargetBinds") {
            $0.mappingSurviving("node", to: .nodes, as: .drawnSubject, map)
        }
        for key in ["materialColorBinds", "textureTransformBinds"] {
            expression.compactMapObjects(key) { $0.mappingSurviving("material", to: .materials, map) }
        }
        return expression
    }

    private static func springBone(_ springBone: JSONObject, _ map: GLTFIndexMap) -> JSONObject {
        var springBone = springBone
        springBone.mapObjects("colliders") { $0.mapping("node", to: .nodes, map) }
        springBone.mapObjects("springs") { spring in
            var spring = spring
            spring.mapIndex("center", to: .nodes, map)
            spring.mapObjects("joints") { $0.mapping("node", to: .nodes, map) }
            return spring
        }
        return springBone
    }

    private static func vrmAnimation(_ animation: JSONObject, _ map: GLTFIndexMap) -> JSONObject {
        var animation = animation
        animation.withObject("humanoid") {
            $0.withObject("humanBones") { mapNamedBones(&$0, map) }
        }
        animation.withObject("expressions") { expressions in
            for group in ["preset", "custom"] {
                expressions.withObject(group) { expressions in
                    for key in Array(expressions.keys) {
                        expressions.withObject(key) { $0.mapIndex("node", to: .nodes, map) }
                    }
                }
            }
        }
        animation.withObject("lookAt") { $0.mapIndex("node", to: .nodes, map) }
        return animation
    }
}

private extension JSONObject {
    /// A negative value means no reference: VRM 0.x and UniVRM write -1 in fields
    /// they always write, such as a bone group's `center`.
    mutating func mapIndex(_ key: String,
                           to array: GLTFArray,
                           as kind: GLTFReferenceKind = .plain,
                           _ map: GLTFIndexMap) {
        guard let index = index(key) else { return }
        set(key, map(array, index, kind))
    }

    /// Every element names an entry, so a negative one is passed on for
    /// ``GLTFReferences/validateIndices(of:)`` to refuse.
    mutating func mapIndices(_ key: String,
                             to array: GLTFArray,
                             as kind: GLTFReferenceKind = .plain,
                             _ map: GLTFIndexMap) {
        guard let indices = ints(key) else { return }
        let remaining = indices.compactMap { map(array, $0, kind) }
        set(key, remaining.isEmpty ? nil : .numbers(remaining))
    }

    /// Every value is an index, as in a primitive's attributes or a morph target.
    mutating func mapIndexValues(to array: GLTFArray, _ map: GLTFIndexMap) {
        for key in Array(keys) {
            mapIndex(key, to: array, map)
        }
    }

    /// Every `textureInfo` directly under this object.
    mutating func mapTextureSlots(_ map: GLTFIndexMap) {
        for key in textureSlotKeys {
            withObject(key) { $0.mapIndex("index", to: .textures, map) }
        }
    }

    func mapping(_ key: String, to array: GLTFArray, _ map: GLTFIndexMap) -> JSONObject {
        var object = self
        object.mapIndex(key, to: array, map)
        return object
    }

    /// The same object, or nil when the entry it names is gone.
    func mappingSurviving(_ key: String,
                          to array: GLTFArray,
                          as kind: GLTFReferenceKind = .plain,
                          _ map: GLTFIndexMap) -> JSONObject? {
        var object = self
        return object.mapsSurviving(key, to: array, as: kind, map) ? object : nil
    }

    /// Rewrites one reference and says whether what it named is still there.
    mutating func mapsSurviving(_ key: String,
                                to array: GLTFArray,
                                as kind: GLTFReferenceKind = .plain,
                                _ map: GLTFIndexMap) -> Bool {
        guard let index = index(key) else { return true }
        guard let mapped = map(array, index, kind) else { return false }
        self[key] = .int(mapped)
        return true
    }

    /// Drops an extension left empty by references that have gone.
    mutating func removeEmpty(_ name: String, keyedBy key: String) {
        guard let carried = object(name), carried[key] == nil else { return }
        removeValue(forKey: name)
    }

    mutating func removeEmpty(_ key: String) {
        guard object(key)?.isEmpty == true else { return }
        removeValue(forKey: key)
    }

    mutating func compactMapObjects(_ key: String, _ transform: (JSONObject) -> JSONObject?) {
        guard self[key] != nil else { return }
        let remaining = objects(key).compactMap(transform)
        set(key, remaining.isEmpty ? nil : remaining)
    }
}

// MARK: - Validation

extension GLTFReferences {
    /// Refuses a document that names an entry it does not hold, including a
    /// negative index in a list.
    ///
    /// A prune or merge would otherwise drop an out of range reference silently.
    static func validateIndices(of json: JSONObject) throws {
        try validateTopLevelIndices(of: json)
        try validateLocalIndices(of: json)
    }

    private static func validateTopLevelIndices(of json: JSONObject) throws {
        let counts = Dictionary(uniqueKeysWithValues: GLTFArray.allCases.map { ($0, json.count($0)) })
        var dangling: (array: GLTFArray, index: Int)?
        let check: GLTFIndexMap = { array, index, _ in
            if !(0..<(counts[array] ?? 0)).contains(index), dangling == nil {
                dangling = (array, index)
            }
            return index
        }

        for array in GLTFArray.allCases {
            for entry in json.objects(array) {
                _ = rewriting(entry, of: array, with: check)
            }
        }
        _ = rewritingRootExtensions(json.object("extensions") ?? [:], with: check)

        if let dangling {
            throw VRMError._dataInconsistent(
                "the document names \(dangling.array.rawValue) \(dangling.index), and holds "
                + "\(counts[dangling.array] ?? 0)"
            )
        }
    }

    /// Refuses a channel naming a sampler its animation does not hold, which
    /// ``animation(_:_:)`` would otherwise drop silently.
    private static func validateLocalIndices(of json: JSONObject) throws {
        for (position, animation) in json.objects(.animations).enumerated() {
            let samplers = animation.count("samplers")
            for channel in animation.objects("channels") {
                guard let sampler = channel.index("sampler") else {
                    throw VRMError._dataInconsistent("animations \(position) has a channel naming no sampler")
                }
                guard sampler < samplers else {
                    throw VRMError._dataInconsistent(
                        "animations \(position) names sampler \(sampler), and holds \(samplers)"
                    )
                }
            }
        }
    }
}
