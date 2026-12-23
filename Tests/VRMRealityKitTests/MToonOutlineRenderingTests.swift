#if canImport(RealityKit)
import Foundation
import RealityKit
import Testing
import VRMKit
import VRMTestSupport
@testable import VRMRealityKit

/// What the MToon outline actually measures on screen. Both width modes are
/// defined in units the parameter rows cannot show, meters of world space and
/// a fraction of the screen height, so they are asserted against pixels.
@Suite
@MainActor
struct MToonOutlineRenderingTests {
    private static let size = 256
    /// Leaves room around the cube for the outline band to land in.
    private static let cubeScale: Float = 0.3
    private static let width: Float = 0.06

    /// A cube turned 45°, since head-on every normal would point at the camera and
    /// the inverted hull would widen nothing. The fixture's node scales the mesh by
    /// 100, so a width resolved in mesh space comes out a hundred times too wide.
    @available(iOS 18.0, macOS 15.0, visionOS 2.0, *)
    private func cube(outlinedWith mode: MToonOutlineWidthMode?,
                      scale: SIMD3<Float>,
                      x: Float = 0) async throws -> Entity {
        let style = MToonConversionStyle(outlineWidthMode: mode ?? .worldCoordinates,
                                         outlineWidthFactor: mode == nil ? 0 : Self.width,
                                         outlineColorFactor: SIMD4<Float>(1, 0, 0, 1))
        let entity = try await GLTFEntityLoader(withURL: GLTFSampleAsset.animatedMorphCube.url,
                                                      shaders: [MToonShader(source: .convertAll(style))]).loadEntity()
        let root = Entity()
        root.addChild(entity)
        root.scale = scale
        root.orientation = simd_quatf(angle: .pi / 4, axis: SIMD3<Float>(0, 1, 0))
        root.position = SIMD3<Float>(x, 0, 0)
        return root
    }

    @available(iOS 18.0, macOS 15.0, visionOS 2.0, *)
    private func cube(outlinedWith mode: MToonOutlineWidthMode?,
                      scale: Float,
                      x: Float = 0) async throws -> Entity {
        try await cube(outlinedWith: mode, scale: SIMD3<Float>(repeating: scale), x: x)
    }

    private func isDrawn(_ pixel: SIMD3<Float>) -> Bool { pixel.max() > 8 }

    /// The drawn pixels across the middle row: the silhouette's width.
    private func silhouetteWidth(_ image: [[SIMD3<Float>]]) -> Int {
        image[image.count / 2].count(where: isDrawn)
    }

    /// Neither width mode inherits the model-to-world scale, so scaling or squashing the entity
    /// leaves the band as thick. MToon measures a screen-space width against the screen
    /// *height*, so widening the viewport must not change the sideways band either.
    @Test
    func testOutlineWidthIgnoresEntityScaleAndIsMeasuredAgainstScreenHeight() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *), OffscreenRenderer.isAvailable,
              TestSupport.isMToonRenderingAvailable else { return }
        let atScale = SIMD3<Float>(repeating: Self.cubeScale)
        let doubled = SIMD3<Float>(repeating: Self.cubeScale * 2)
        let squashed = SIMD3<Float>(Self.cubeScale * 2, Self.cubeScale * 0.5, Self.cubeScale)

        func drawnWidth(_ mode: MToonOutlineWidthMode?,
                        scale: SIMD3<Float>,
                        viewportWidth: Int = Self.size) async throws -> Int {
            let image = try OffscreenRenderer.render(await cube(outlinedWith: mode, scale: scale),
                                                     width: viewportWidth, height: Self.size)
            return silhouetteWidth(image)
        }

        // How many pixels the outline adds to the silhouette's width, measured
        // against the bare cube so the cube's own size cancels out.
        let bare = try await drawnWidth(nil, scale: atScale)
        let bareDoubled = try await drawnWidth(nil, scale: doubled)
        let screen = try await drawnWidth(.screenCoordinates, scale: atScale) - bare
        let world = try await drawnWidth(.worldCoordinates, scale: atScale) - bare
        #expect(screen > 4, "no screen-space outline band to measure")
        #expect(world > 4, "no world-space outline band to measure")

        let variants: [(name: String, baseline: Int, growth: Int)] = [
            ("screen-space at twice the scale", screen,
             try await drawnWidth(.screenCoordinates, scale: doubled) - bareDoubled),
            ("world-space at twice the scale", world,
             try await drawnWidth(.worldCoordinates, scale: doubled) - bareDoubled),
            ("screen-space squashed to \(squashed)", screen,
             try await drawnWidth(.screenCoordinates, scale: squashed) - drawnWidth(nil, scale: squashed)),
            ("screen-space on a 2:1 viewport", screen,
             try await drawnWidth(.screenCoordinates, scale: atScale, viewportWidth: Self.size * 2)
                - drawnWidth(nil, scale: atScale, viewportWidth: Self.size * 2))
        ]
        for variant in variants {
            #expect(abs(variant.growth - variant.baseline) <= 2,
                    "\(variant.name): the outline grew the silhouette by \(variant.growth)px, \(variant.baseline)px at the baseline")
        }
    }

    /// What separates the two modes: pull the camera back and a screen-space
    /// outline holds its pixels while a world-space one shrinks with the model.
    /// Nothing else here tells them apart, orthographic shrinking neither.
    @Test
    func testScreenCoordinateWidthHoldsItsPixelsAsWorldCoordinateWidthShrinks() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *), OffscreenRenderer.isAvailable,
              TestSupport.isMToonRenderingAvailable else { return }
        let near: Float = 1.2
        let far = near * 3

        func drawnWidth(_ mode: MToonOutlineWidthMode?, at distance: Float) async throws -> Int {
            let image = try OffscreenRenderer.renderPerspective(await cube(outlinedWith: mode, scale: Self.cubeScale),
                                                                size: Self.size, distance: distance)
            return silhouetteWidth(image)
        }

        let bareNear = try await drawnWidth(nil, at: near)
        let bareFar = try await drawnWidth(nil, at: far)
        let screenNear = try await drawnWidth(.screenCoordinates, at: near) - bareNear
        let screenFar = try await drawnWidth(.screenCoordinates, at: far) - bareFar
        let worldNear = try await drawnWidth(.worldCoordinates, at: near) - bareNear
        let worldFar = try await drawnWidth(.worldCoordinates, at: far) - bareFar

        #expect(screenNear > 8, "no outline band to measure")
        // Held, not fixed: the width comes from a first-order probe of the
        // projection, which reads a few percent wide close to the camera.
        #expect(screenFar * 4 > screenNear * 3,
                "screen-space outline measured \(screenNear)px near and \(screenFar)px far, expected it to hold")
        // A fixed distance in the world, so tripling the distance leaves about
        // a third of the pixels.
        #expect(worldFar * 2 < worldNear,
                "world-space outline measured \(worldNear)px near and \(worldFar)px far, expected it to shrink")
    }

    /// The outline is drawn past the mesh's bounding box, so it needs a culling
    /// margin: without one RealityKit drops the pass as soon as that box leaves
    /// the frustum, taking an outline that is still on screen with it.
    @Test
    func testOutlineSurvivesCullingAtTheFrustumEdge() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *), OffscreenRenderer.isAvailable,
              TestSupport.isMToonRenderingAvailable else { return }
        // Far enough right that the cube itself is outside the frustum and only
        // its outline reaches back in.
        let offscreen: Float = 1.45
        let bare = try OffscreenRenderer.render(await cube(outlinedWith: nil, scale: Self.cubeScale, x: offscreen),
                                                size: Self.size)
        let outlined = try OffscreenRenderer.render(await cube(outlinedWith: .worldCoordinates,
                                                               scale: Self.cubeScale,
                                                               x: offscreen),
                                                    size: Self.size)

        #expect(silhouetteWidth(bare) == 0, "the cube itself must be off screen for this to measure culling")
        #expect(silhouetteWidth(outlined) > 0, "the outline was culled with the bounding box it reaches outside of")
    }

    /// Far from a perspective camera a screen-coordinate width's world offset grows toward
    /// the mesh radius that sizes the culling margin; within it, the pass must survive culling.
    @Test
    func testScreenCoordinateOutlineSurvivesCullingAtTheFrustumEdgeFarAway() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *), OffscreenRenderer.isAvailable,
              TestSupport.isMToonRenderingAvailable else { return }
        let distance: Float = 6
        // A 60° vertical field of view on a square viewport frames this
        // half-width at the cube's depth.
        let frameHalfWidth = distance * tan(Float.pi / 6)
        // Far enough right that the cube itself is outside the frustum, near
        // enough that the outline reaches in: 0.06 of the screen height is
        // 0.06 * 2 * distance * tan(30°) ≈ 0.42 in the world here.
        let offscreen = frameHalfWidth + 0.65

        let bare = try OffscreenRenderer.renderPerspective(
            await cube(outlinedWith: nil, scale: Self.cubeScale, x: offscreen),
            size: Self.size, distance: distance)
        let outlined = try OffscreenRenderer.renderPerspective(
            await cube(outlinedWith: .screenCoordinates, scale: Self.cubeScale, x: offscreen),
            size: Self.size, distance: distance)

        #expect(silhouetteWidth(bare) == 0, "the cube itself must be off screen for this to measure culling")
        #expect(silhouetteWidth(outlined) > 0, "the outline was culled with the bounding box it reaches outside of")
    }

    /// The geometry modifier clamps its offset to the bounds margin the loader
    /// granted the pass, so a distant screen-space outline saturates at the mesh
    /// radius. The saturated band still scales with the entity, which pins the
    /// clamp to that margin rather than to a distance in the world.
    @Test
    func testScreenCoordinateWidthSaturatesAtTheCullingMarginFarAway() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *), OffscreenRenderer.isAvailable,
              TestSupport.isMToonRenderingAvailable else { return }
        func growth(scale: Float, distance: Float) async throws -> Int {
            let bare = try OffscreenRenderer.renderPerspective(
                await cube(outlinedWith: nil, scale: scale), size: Self.size, distance: distance)
            let outlined = try OffscreenRenderer.renderPerspective(
                await cube(outlinedWith: .screenCoordinates, scale: scale), size: Self.size, distance: distance)
            return silhouetteWidth(outlined) - silhouetteWidth(bare)
        }

        // Near the camera the nominal screen width fits inside the margin and
        // is drawn in full; far away it saturates to a fixed world distance, so
        // the band thins with distance instead of holding its pixels.
        let nominal = try await growth(scale: Self.cubeScale, distance: 3)
        let saturated = try await growth(scale: Self.cubeScale, distance: 30)
        #expect(nominal > 8, "no outline band to measure")
        #expect(saturated * 2 < nominal,
                "expected the far outline to saturate below \(nominal)px, measured \(saturated)px")

        // The margin is measured in mesh space, so scaling the entity scales
        // the saturated band with it.
        let saturatedAtDoubleScale = try await growth(scale: Self.cubeScale * 2, distance: 30)
        #expect(abs(saturatedAtDoubleScale - saturated * 2) <= 2,
                "saturated band measured \(saturated)px, then \(saturatedAtDoubleScale)px at twice the scale")
    }

    /// The hull lies behind the surface it outlines, so a blended surface that writes depth
    /// hides it, and only the band around the silhouette is drawn.
    @Test
    func testOutlineStaysHiddenBehindABlendedSurfaceWritingDepth() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *), OffscreenRenderer.isAvailable,
              TestSupport.isMToonRenderingAvailable else { return }
        let data = try GLTFSampleAsset.animatedMorphCube.rewritingJSON { json in
            var materials = json.objects("materials")
            materials[0] = [
                "alphaMode": "BLEND",
                "pbrMetallicRoughness": ["baseColorFactor": [0, 1, 0, 0.5]],
                "extensions": ["VRMC_materials_mtoon": [
                    "specVersion": "1.0",
                    "transparentWithZWrite": true,
                    "shadeColorFactor": [0, 1, 0],
                    "outlineWidthMode": "worldCoordinates",
                    "outlineWidthFactor": .double(Double(Self.width)),
                    "outlineColorFactor": [1, 0, 0],
                    "outlineLightingMixFactor": 0
                ]]
            ]
            // A second blended material at a queue of its own, above the frame and nearer the
            // camera, so that sorting by distance alone would draw the outline first.
            materials.append(["alphaMode": "BLEND"])
            json["materials"] = .objects(materials)
            json["extensionsUsed"] = ["VRMC_materials_mtoon"]
            var meshes = json.objects("meshes")
            var primitives = meshes[0].objects("primitives")
            primitives[0]["material"] = .int(materials.count - 1)
            meshes.append(["primitives": .objects(primitives)])
            json["meshes"] = .objects(meshes)
            var nodes = json.objects("nodes")
            nodes.append(["mesh": .int(meshes.count - 1), "translation": [-4, 4, 4]])
            json["nodes"] = .objects(nodes)
            json["scenes"] = [["nodes": [0, .int(nodes.count - 1)]]]
        }
        let root = Entity()
        root.addChild(try await GLTFEntityLoader(withData: data).loadEntity())
        root.scale = SIMD3<Float>(repeating: Self.cubeScale)
        root.orientation = simd_quatf(angle: .pi / 4, axis: SIMD3<Float>(0, 1, 0))

        let row = try OffscreenRenderer.render(root, size: Self.size)[Self.size / 2]
        let band = try #require(row.first(where: isDrawn))
        #expect(band.x > band.y, "no outline to hide, the silhouette measured \(band)")
        let surface = row[(Self.size / 2 - 16)..<(Self.size / 2 + 16)]
        #expect(surface.allSatisfy { $0.y > 8 }, "no surface to look through")
        #expect(surface.allSatisfy { $0.x <= 8 }, "the outline shows through the surface")
    }

#if !os(visionOS)
    /// The parameter rows are written into the texture the materials already
    /// sample, so a flush past the first rewrites no material, and what is drawn
    /// still has to follow the rows.
    @Test
    func testRowsWrittenAfterTheFirstFlushAreDrawn() async throws {
        guard #available(iOS 18.0, macOS 15.0, visionOS 2.0, *), OffscreenRenderer.isAvailable,
              TestSupport.isMToonRenderingAvailable else { return }
        let root = try await cube(outlinedWith: .worldCoordinates, scale: Self.cubeScale)
        let entity = try #require(root.children.first as? GLTFEntity)
        let state = try #require(entity.mtoonState(forMaterialIndex: 0))

        // The outline is the widest thing on screen, so the silhouette's first
        // drawn pixel is the band and nothing else.
        func outlinePixel() throws -> SIMD3<Float> {
            let image = try OffscreenRenderer.render(root, size: Self.size)
            return try #require(image[image.count / 2].first(where: isDrawn))
        }
        func setOutlineColor(_ color: SIMD3<Float>) {
            entity.setMaterialColor(SIMD4<Float>(color, 1), for: .outlineColor, ofMaterial: 0)
        }

        setOutlineColor(SIMD3<Float>(0, 1, 0))
        let green = try outlinePixel()
        let texture = try #require(state.parameterTexture)
        #expect(!state.updatesMaterialsOnFlush, "the first flush installs the texture, later ones must not")

        setOutlineColor(SIMD3<Float>(0, 0, 1))
        let blue = try outlinePixel()

        #expect(state.parameterTexture === texture, "the flush allocated a parameter texture instead of writing one")
        #expect(green.y > green.z, "the green outline measured \(green)")
        #expect(blue.z > blue.y, "the blue outline written in place measured \(blue)")
    }
#endif
}
#endif
