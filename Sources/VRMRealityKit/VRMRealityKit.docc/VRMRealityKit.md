# ``VRMRealityKit``

Render VRM and glTF models with RealityKit.

## Overview

``VRMEntityLoader`` loads a model into a ``VRMEntity`` to add to a RealityKit scene, and ``GLTFEntityLoader`` does the same for a plain glTF. The entity draws and updates itself. Its expressions, gaze, animations and spring bones live on ``VRMEntity/instance``.

## Topics

### Loading and drawing

- ``VRMEntityLoader``
- ``VRMEntity``
- ``GLTFEntityLoader``
- ``GLTFEntity``

### Driving a model

- <doc:DrivingAModel>

### Shading

- <doc:CustomMaterialShaders>
- ``GLTFMaterialShader``
- ``MToonShader``
