#if canImport(RealityKit)
import VRMKitRuntime

/// What an entity loaded with ``GLTFRenderResources/onDemand`` keeps until it builds its
/// render resources: what the build takes, and what the app set on the materials meanwhile,
/// for the build to apply.
@available(iOS 18.0, macOS 15.0, visionOS 2.0, *)
@MainActor
final class GLTFDeferredRenderResources {
    /// The loader's, which the build adds to as a load does.
    let resources: GLTFResourceCache
    /// The loader's, since the build shares ``resources`` with its loads.
    let queue: GLTFLoadQueue
    let meshes: [GLTFSceneBuilder.DeferredMesh]
    /// The build every caller awaits; nil before the first call, and after one failed.
    var build: Task<Void, any Error>?

    /// What ``GLTFEntity/setPassEnabled(_:named:forMaterials:)`` set, by pass name.
    private(set) var passes: [String: PassSetting] = [:]
    /// What ``GLTFEntity/setMaterialsHidden(_:forMaterials:)`` set, by material index.
    private(set) var hiddenMaterials: [Int: Bool] = [:]

    /// One pass as set: for every slot drawing it, then per material over that.
    struct PassSetting {
        var isEnabled: Bool?
        var materials: [Int: Bool] = [:]
    }

    init(resources: GLTFResourceCache, queue: GLTFLoadQueue, meshes: [GLTFSceneBuilder.DeferredMesh]) {
        self.resources = resources
        self.queue = queue
        self.meshes = meshes
    }

    /// A setting for every slot overrides what was set per material before it.
    func setPassEnabled(_ isEnabled: Bool, named name: String, forMaterials materials: Set<Int>?) {
        guard let materials else {
            passes[name] = PassSetting(isEnabled: isEnabled)
            return
        }
        for material in materials {
            passes[name, default: PassSetting()].materials[material] = isEnabled
        }
    }

    func setMaterialsHidden(_ isHidden: Bool, forMaterials materials: Set<Int>) {
        for material in materials {
            hiddenMaterials[material] = isHidden
        }
    }
}
#endif
