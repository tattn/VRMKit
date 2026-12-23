# Driving a Model Every Frame

Pose a model from tracking or IK, and cut what each frame and each load costs.

## Overview

A ``VRMEntity`` updates itself every render frame: animations, then node constraints, the gaze, spring bones and skinning. Code that moves the model itself joins that update at a fixed stage, so what follows reads the pose it wrote.

### Pose the model inside the update

```swift
model.setUpdateHandler({ [weak model] _ in
    guard let pose = model?.pose, let head = model?.instance?.node(for: .head) else { return }
    pose.setLocalRotation(trackedHeadRotation, ofNode: head)
}, at: .afterAnimation)
```

Write to ``GLTFEntity/pose`` rather than to the node entities, which are only a copy of it. A bone posed on its entity instead has to be followed by ``GLTFEntity/invalidateSkinPose()``.

### Push the spring bones around

```swift
model.instance?.springBoneConfiguration.externalForce = SIMD3<Float>(1, 0, 0) // wind
model.instance?.resetSpringBones() // after teleporting the model
```

### Track a face

Look each expression up once, then set the weights by handle, which costs no dictionary lookup per frame:

```swift
let jawOpen = instance.expressionHandle(for: .custom("jawOpen"))
var weights = instance.makeExpressionWeights()

// Every frame:
if let jawOpen { weights[jawOpen] = trackedJawOpen }
instance.setExpressions(weights)
```

Expressions left unset keep the weights they had.

### Copy fewer nodes

Keeping every node entity a copy of the pose is most of what posing a model costs. Narrow it to the bones you read or attach things to:

```swift
if let hand = model.instance?.node(for: .rightHand) {
    model.nodeEntitySynchronization = .nodes([hand])
}
```

### Load an edited model again

An avatar editor loads almost the same model again and again. Hand each loader the one before it, and only the images that changed are decoded and uploaded:

```swift
let loader = VRMEntityLoader(vrm: editedVRM)
await loader.reuseTextures(from: previousLoader)
let entity = try await loader.loadEntity()
```

### Load less

An app that only shows the model from outside can skip preparing the first-person meshes. An app drawing the model with a renderer of its own can also leave the RealityKit textures, materials and meshes unbuilt until ``GLTFEntity/buildRenderResources()`` asks for them:

```swift
let loader = VRMEntityLoader(vrm: vrm, preparesFirstPerson: false, renderResources: .onDemand)
```
