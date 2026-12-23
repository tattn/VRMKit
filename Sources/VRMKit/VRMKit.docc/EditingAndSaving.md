# Editing and Saving Models

Merge content into a VRM or glTF, change its nodes and metadata, and write new assets.

## Overview

``GLTFEditableDocument`` edits an asset's glTF JSON and writes it back out as a GLB. Fields VRMKit does not model are carried over untouched. Every edit but ``GLTFEditableDocument/prune()`` leaves existing indices as they are, so VRM extensions keep pointing at the same nodes.

The document is a value type: a copy taken before an edit keeps the document as it was. Indices are typed, so a ``GLTFNodeIndex`` cannot reach an edit that expects a ``GLTFMaterialIndex``.

### Merge content into a model

```swift
let vrm = try VRM(data: data)
var document = try GLTFEditableDocument(data: data)
if let hand = vrm.nodeIndex(of: .leftHand) {
    let item = try GLTFDocument(withURL: itemURL)
    try document.append(item, under: GLTFNodeIndex(hand), name: "item", materials: .mtoon)
}
try document.serialize().write(to: outputURL)
```

``GLTFEditableDocument/append(_:under:name:transform:materials:)`` copies what the source's default scene draws and embeds its external resources. ``GLTFEditableDocument/append(_:sceneAt:under:name:transform:materials:)`` picks another scene.

``GLTFMaterialConversion/mtoon`` writes the copied materials as MToon, so an item is shaded like the model it joins. ``GLTFEditableDocument/convertMaterialsToMToon(at:style:)`` does the same for materials already in the document.

### Edit the node graph

```swift
let node = try document.addNode(name: "item")
try document.detachNode(at: unwantedNode)

let result = try document.prune()
let stillThere = result.newIndex(of: node)
```

``GLTFEditableDocument/detachNode(at:)`` cuts a subtree off from its parent and scenes but keeps its contents, and ``GLTFEditableDocument/moveNode(at:to:)`` attaches it again elsewhere.

``GLTFEditableDocument/prune()`` drops what detached subtrees left behind and renumbers the rest. Look up any index held from before in the ``GLTFPruneResult`` it returns. A node that something still references keeps its transform but stops drawing, so a humanoid bone or a spring joint stays in place.

### Rewrite the metadata

```swift
try document.setVRMName("Alicia")
try document.setVRMAuthors(["Author"])
try document.setVRMThumbnail(pngData)
```

Each edit writes the form the model's VRM version uses and leaves every other field alone. A document that declares neither VRM 1.0 nor VRM 0.x is refused.

### Add spring bones

Merged content moves rigidly with its parent until a spring swings it. The two VRM versions describe springs differently, so each has its own edit:

```swift
// VRM 1.0: the joints a spring runs down, each below the one before it.
try document.addVRM1SpringBone(VRM1Spring(joints: strapNodes, stiffness: 1, dragForce: 0.4))

// VRM 0.x: the nodes a swing starts at, with everything below them.
try document.addVRM0SpringBone(VRM0SpringBoneGroup(rootBones: [strapRoot]))
```

### Write a VRM animation

A `.vrma` holds a skeleton, the tracks that move it, and the ``HumanoidBone`` each node stands for. ``GLTFEditableDocument/addRestSkeleton(of:)`` copies the skeleton from a model:

```swift
var document = GLTFEditableDocument()
let skeleton = try document.addRestSkeleton(of: vrm)
try document.setVRMAnimationHumanoid(skeleton.bones)
if let arm = skeleton.bones[.rightUpperArm] {
    try document.addAnimation(name: "wave", tracks: [
        GLTFAnimationTrack(node: arm, times: [0, 1], values: .rotation([rest, raised])),
    ])
}
let vrma = try document.serialize()
```

To animate expressions too, add a node for each with ``GLTFEditableDocument/addExpressionNodes(preset:custom:)``, declare them with ``GLTFEditableDocument/setVRMAnimationExpressions(_:)``, and write each weight as the X of its node's translation.

### Build a mesh

``GLTFEditableDocument/addMesh(_:under:name:transform:materials:)`` writes vertex data without laying out accessors and buffer views by hand:

```swift
var document = GLTFEditableDocument()
let plate = GLTFTriangleMesh(positions: positions,
                             textureCoordinates: uvs,
                             indices: [0, 1, 2, 0, 2, 3],
                             material: GLTFSimpleMaterial(baseColorImage: pngData, isUnlit: true))
try document.addMesh(plate, name: "signboard")
try document.serialize().write(to: outputURL)
```

A ``GLTFTriangleMesh`` is one indexed triangle mesh with one material. Author anything richer elsewhere and merge it.
