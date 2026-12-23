# ``VRMKitRuntime``

Pose and animate a loaded model without depending on a renderer.

## Overview

A ``GLTFAsset`` holds what one scene draws. A ``VRMInstance`` built from it runs the model's animations, expressions, node constraints, gaze and spring bones, and a ``GLTFInstance`` does the same for a plain glTF.

VRMRealityKit drives one of these for every model it loads, and re-exports this module. Depend on it directly only to draw models with a renderer of your own.

## Topics

### Models

- ``GLTFAsset``
- ``GLTFInstance``
- ``VRMInstance``
- ``GLTFPose``
