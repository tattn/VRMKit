#if canImport(RealityKit)
/// When a loader builds what RealityKit draws a model with: its textures, materials, meshes
/// and the GPU deformation of those meshes.
///
/// An app drawing the model with a renderer of its own reads the node graph, the pose and
/// ``GLTFEntity/instance``, none of which needs them, while the textures alone are most of
/// the memory a loaded model takes.
public enum GLTFRenderResources: Sendable, Hashable {
    /// With the model, so the loaded entity draws at once.
    case immediate
    /// Once ``GLTFEntity/buildRenderResources()`` asks for them. Until then the entity holds
    /// its node entities, pose and instance, and its asset still reads which cutouts draw
    /// opaque, but nothing under it draws.
    case onDemand
}
#endif
