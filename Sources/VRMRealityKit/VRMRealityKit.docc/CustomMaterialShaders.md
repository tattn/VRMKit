# Writing a Material Shader

Decide how materials render, animate them at runtime, and draw extra passes.

## Overview

Both loaders take a chain of ``GLTFMaterialShader`` values, `[MToonShader()]` by default. Each material goes to the shaders in order, and one that no shader claims renders through the built-in Unlit / PBR path.

### Claim a material

Return a ``GLTFShadedMaterial`` to draw the material, or nil to pass it on:

```swift
final class FlatShader: GLTFMaterialShader {
    func makeMaterial(for context: GLTFMaterialShaderContext) throws -> GLTFShadedMaterial? {
        guard context.material.name == "Flat" else { return nil }
        var material = UnlitMaterial()
        if let texture = context.material.pbrMetallicRoughness?.baseColorTexture {
            material.color = .init(texture: try context.materialTexture(withTextureIndex: texture.index))
        }
        return GLTFShadedMaterial(material: material)
    }
}

let loader = try VRMEntityLoader(withURL: url, shaders: [FlatShader(), MToonShader()])
```

To adjust the built-in result instead of replacing it, start from ``GLTFMaterialShaderContext/standardMaterial()``.

### Animate the material

``GLTFEntity/setMaterialColor(_:for:ofMaterial:)`` recolors any material at runtime. For controls of your own, give the material a ``VRMAnimatableMaterialState``. Each loaded entity gets its own state, and the state writes its values into the material:

```swift
final class GlowState: VRMAnimatableMaterialState {
    var intensity: Float = 1

    func apply(to material: any Material) -> any Material {
        guard var material = material as? PhysicallyBasedMaterial else { return material }
        material.emissiveIntensity = intensity
        return material
    }
}

final class GlowShader: GLTFMaterialShader {
    func makeMaterial(for context: GLTFMaterialShaderContext) throws -> GLTFShadedMaterial? {
        GLTFShadedMaterial(material: try context.standardMaterial(),
                           makeAnimatableState: { GlowState() })
    }
}
```

Edit it through ``GLTFEntity/updateMaterialStates(_:forMaterials:_:)``. The closure returns whether it changed anything, and only changed materials are pushed to the GPU:

```swift
entity.updateMaterialStates(GlowState.self) { state in
    guard state.intensity != 4 else { return false }
    state.intensity = 4
    return true
}
```

### Add a pass

A shaded material can carry extra ``GLTFShadedMaterial/Pass`` values that draw the same mesh again, as MToon's outline does. Build a pass hidden to show it later:

```swift
final class HighlightShader: GLTFMaterialShader {
    func makeMaterial(for context: GLTFMaterialShaderContext) throws -> GLTFShadedMaterial? {
        var highlight = UnlitMaterial(color: .yellow)
        highlight.blending = .transparent(opacity: 0.5)
        return GLTFShadedMaterial(material: try context.standardMaterial(),
                                  additionalPasses: [.init(material: highlight,
                                                           name: "highlight",
                                                           isInitiallyEnabled: false)])
    }
}
```

``GLTFEntity/setPassEnabled(_:named:forMaterials:)`` shows and hides it, for the whole model or for the materials under a node:

```swift
let selection = entity.materialIndices(under: selectedNode)
entity.setPassEnabled(true, named: "highlight", forMaterials: selection)
entity.setPassEnabled(false, named: MToonShader.outlinePassName)
```

A pass draws before its material. Set ``GLTFShadedMaterial/Pass/drawsAfterMaterial`` on one that lies behind a blended material writing depth, as an outline does, or it shows through the material.

A pass whose geometry modifier moves vertices outside the mesh's bounds also sets ``GLTFShadedMaterial/Pass/applyBoundsBudget``, or RealityKit culls it by the bounds it has outgrown.

### Order blended materials

Within one mesh, blended materials at different ``GLTFShadedMaterial/renderQueue`` values draw in queue order rather than by distance. ``GLTFMaterialShaderContext/resolvedRenderQueue()`` returns the order the model was authored with.

### Draw MToon with your own Metal functions

``MToonShaderFunctions`` replaces the Metal functions MToon draws with. Include `Sources/VRMRealityKit/Shaders/MToonRealityKit.h` from the VRMKit revision you depend on, since the layout it reads is not a stable API:

```metal
#include "MToonRealityKit.h"

[[visible]]
void glowingSurface(realitykit::surface_parameters params)
{
    half4 baseColor = mtoonParameter(params.textures(), mtoonRowBaseColor);
    half4 glow = mtoonUserParameter(params.textures(), 0);
    float3 color = float3(baseColor.rgb + glow.rgb);
    params.surface().set_emissive_color(half3(mtoonOutputColor(params.uniforms().custom_parameter(), color)));
}
```

Ask for as many user parameters as the functions read, and set them on ``MToonAnimatableMaterialState``:

```swift
let library = try device.makeDefaultLibrary(bundle: .main)
let functions = MToonShaderFunctions(surface: .init(named: "glowingSurface", in: library))
let shader = MToonShader(functions: functions, userParameterCount: 1)

entity.updateMaterialStates(MToonAnimatableMaterialState.self) { $0.setUserParameter(glow, at: 0) }
```

The shading math in `MToonCore.h`, `MToonLayout.h` and `MToonSampling.h` uses no RealityKit, so a renderer of your own can share it.
