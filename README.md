<h1 align="center">VRMKit</h1>

<h5 align="center">VRM loader and VRM renderer</h5>

<div align="center">
  <a href="https://github.com/tattn/VRMKit/actions/workflows/ci.yml">
    <img src="https://github.com/tattn/VRMKit/actions/workflows/ci.yml/badge.svg" />
  </a>
  <a href="./LICENSE">
    <img src="https://img.shields.io/badge/license-MIT-green.svg?style=flat-square" alt="license:MIT" />
  </a>
</div>

<br />

https://github.com/user-attachments/assets/5bf25ec5-29e7-4e74-a270-0012aac7a56a

To learn about VRM, see [vrm.dev](https://vrm.dev/en/).

# Features

- [x] Load VRM 0.x and 1.0 files
- [x] Render VRM models on RealityKit
- [x] Face morphing (blend shape)
- [x] Bone animation (skin / joint)
- [x] Physics (spring bone, including the VRM 1.0 extended colliders and limits)
- [x] Look at (eye bone / expression)
- [x] MToon rendering and custom material shaders
- [x] Render plain glTF / GLB with animations
- [x] VRM animation (.vrma) retargeting
- [x] Edit and save glTF / VRM as GLB

# Requirements

- Swift 6.0+
- VRMKit: iOS 15.0+ / macOS 12.0+ / visionOS 2.0+ / watchOS 8.0+
- VRMRealityKit: iOS 18.0+ / macOS 15.0+ / visionOS 2.0+

# Installation

## Swift Package Manager

```swift
.package(url: "https://github.com/tattn/VRMKit.git", from: "0.11.0")
```

For SceneKit rendering, use [0.10.0](https://github.com/tattn/VRMKit/releases/tag/0.10.0).

# Usage

These examples cover the basics. The [documentation](https://tattn.github.io/VRMKit/documentation/) describes the full API, with guides to:

- [Editing and saving models](https://tattn.github.io/VRMKit/documentation/vrmkit/editingandsaving/)
- [Driving a model every frame](https://tattn.github.io/VRMKit/documentation/vrmrealitykit/drivingamodel/)
- [Writing a material shader](https://tattn.github.io/VRMKit/documentation/vrmrealitykit/custommaterialshaders/)

## Load VRM

```swift
import VRMKit

let vrm = try VRM(named: "model.vrm")
// let vrm = try VRM(withURL: URL(fileURLWithPath: "/path/to/model.vrm"))
// let vrm = try VRM(data: data)

// VRM meta data
vrm.name
try vrm.thumbnail
vrm.document.gltf.nodes[0].name

// Bones use the VRM 1.0 names, whichever version the model is.
vrm.nodeIndex(of: .leftThumbMetacarpal)

// The rest of the metadata is version specific.
switch vrm {
case .v0(let vrm0): vrm0.meta.author
case .v1(let vrm1): vrm1.meta.authors
}
```

## Render VRM

```swift
import RealityKit
import SwiftUI
import VRMRealityKit

struct ContentView: View {
    var body: some View {
        RealityView { content in
            guard let model = try? await VRMEntityLoader(named: "model.vrm").loadEntity() else { return }
            content.add(model)
        }
    }
}
```

`loadEntity()` returns a `VRMEntity`, which draws its `VRMInstance` (`model.instance`): expressions, humanoid bones, spring bones and animation live on the instance.

The model updates every frame automatically. To drive the timing yourself, set `isAutomaticUpdateEnabled = false` and call `update(deltaTime:)`.

## Expressions / blend shapes

<img src="https://github.com/tattn/VRMKit/raw/main/.github/alicia_joy.png" width="100px" alt="joy" /><img src="https://github.com/tattn/VRMKit/raw/main/.github/alicia_angry.png" width="100px" alt="angry" /><img src="https://github.com/tattn/VRMKit/raw/main/.github/alicia_><.png" width="100px" alt="><" />

```swift
guard let instance = model.instance else { return }
instance.setExpressions([.preset(.happy): 1.0])
instance.setExpressions([.preset(.blink): 1.0, .custom("><"): 0.5])

for expression in instance.availableExpressions {
    print(expression.key, expression.name) // preset(.happy) Joy
}
```

VRM 0.x and 1.0 share this API: a 0.x blend shape group such as `joy` is set as `.happy`.

## Look at

```swift
instance.lookAtTarget = .position(SIMD3<Float>(0, 1.4, 1)) // a point in world space
instance.lookAtTarget = .angles(yaw: 15, pitch: -5)        // degrees from the head's forward
instance.lookAtTarget = nil                                // back to rest
```

The eyes follow the target as it or the model moves, turning eye bones or weighing look expressions as the model declares.

## First person

```swift
instance.firstPersonRenderMode = .firstPerson // a camera at the model's own eyes, as in VR
```

## Bone animation

<img src="https://github.com/tattn/VRMKit/raw/main/.github/alicia_humanoid.png" width="200px" alt="Humanoid" />

```swift
let neckRotation = simd_quatf(angle: 20 * .pi / 180, axis: SIMD3<Float>(0, 0, 1))
if let pose = model.pose, let neck = model.instance?.node(for: .neck) {
    pose.setLocalRotation(pose.localTransform(ofNode: neck).rotation * neckRotation, ofNode: neck)
}
```

## VRM animation (.vrma)

A `.vrma` file retargets onto any loaded model, VRM 1.0 and 0.x alike. It drives humanoid bone rotations, the hips motion scaled to the model's size, expressions, and the gaze through `lookAtTarget`.

```swift
let animation = try VRMAnimation(named: "walk.vrma")
let controller = try instance.playAnimation(animation, loops: true)
controller.speed = 2        // a negative speed plays backwards
controller.isPaused = true  // holds the pose
controller.seek(to: 0.5)
controller.stop()
```

## MToon rendering

<details>
<summary>Details</summary>

MToon materials render by default on iOS and macOS. visionOS falls back to Unlit / PBR materials, because RealityKit's `CustomMaterial` is unavailable there.

```swift
model.setMToonLighting(direction: SIMD3<Float>(0, 0, -1),
                       color: SIMD3<Float>(1, 1, 1),
                       ambient: SIMD3<Float>(0.1, 0.1, 0.1))
```

Both loaders take a chain of material shaders. Each material goes to the shaders in order, and one that no shader claims renders through the built-in Unlit / PBR path.

```swift
// The default chain is [MToonShader()].
let noMToon = try VRMEntityLoader(named: "model.vrm", shaders: [])

// Toon-shade a plain glTF, or a VRM whose materials are not MToon.
let converted = try GLTFEntityLoader(withURL: url, shaders: [MToonShader(source: .convertAll)])

// Your own GLTFMaterialShader joins the same chain.
let custom = try VRMEntityLoader(withData: data, shaders: [MyShader(), MToonShader()])
```

</details>

## Render glTF / GLB

<details>
<summary>Details</summary>

VRMRealityKit also renders plain glTF assets: `.glb` and JSON `.gltf`, including external resources and data URIs.

```swift
let entity: GLTFEntity = try await GLTFEntityLoader(withURL: url).loadEntity()

entity.animations  // [GLTFAnimation]: index, name, duration
let controller = try entity.playAnimation(at: 0, loops: true)  // same controller as above
```

</details>

## Edit and save glTF / VRM

<details>
<summary>Details</summary>

`GLTFEditableDocument` edits a glTF or VRM and writes it back out as a GLB, carrying over the fields VRMKit does not model. It merges other glTF content, edits the node graph, adds meshes, animations and spring bones, rewrites VRM metadata, and authors `.vrma` files.

```swift
let vrm = try VRM(data: data)
var document = try GLTFEditableDocument(data: data)
if let hand = vrm.nodeIndex(of: .leftHand) {
    let item = try GLTFDocument(withURL: itemURL)
    try document.append(item, under: GLTFNodeIndex(hand), name: "item", materials: .mtoon)
}
try document.serialize().write(to: outputURL)
```

</details>

## Renderer limitations

<details>
<summary>Details</summary>

RealityKit meshes and materials cannot express every part of glTF and MToon.

- Only triangle primitives are drawn; `POINTS` and `LINES` primitives are skipped.
- `COLOR_0` vertex colors are ignored.
- One UV set and one `KHR_texture_transform` per material: the first UV-accessed texture decides both. A glTF load that needs more is rejected rather than drawn wrong, while a VRM load renders the approximation.
- Tangents for a primitive without `TANGENT` are averaged from its UV gradients rather than generated with MikkTSpace, so a normal map baked against MikkTSpace can differ along UV seams.
- Blend shapes morph `POSITION` only; `NORMAL` and `TANGENT` deltas are not read.
- Skinning reads `JOINTS_0` / `WEIGHTS_0` only, so a vertex is driven by at most four joints.
- MToon's outline width is capped at a culling margin of the mesh's radius.
- MToon's outline takes its lit color from the runtime light color, because RealityKit does not expose the fully evaluated surface shading to a `CustomMaterial`.
- RealityKit sees only the rest-pose bounds of skinned and morphed meshes, so on iOS 27 and later they opt out of its occlusion culling.

</details>

# Contributing

Pull requests are welcome. Please read [CONTRIBUTING.md](./CONTRIBUTING.md) first: open an issue to discuss anything larger than a bug fix, and keep each pull request to a single purpose.

# Support this project

Donations help me keep working on this project.

[![Donate](https://img.shields.io/badge/Donate-PayPal-green.svg)](https://paypal.me/tattn/)

# License

VRMKit is released under the MIT license. See [LICENSE](./LICENSE) for details.

# Author

Tatsuya Tanaka

<a href="https://x.com/tattn_dev" target="_blank"><img alt="Twitter" src="https://img.shields.io/twitter/follow/tattn_dev.svg?style=social&label=Follow"></a>
<a href="https://github.com/tattn" target="_blank"><img alt="GitHub" src="https://img.shields.io/github/followers/tattn.svg?style=social"></a>
