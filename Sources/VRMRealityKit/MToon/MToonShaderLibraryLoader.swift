#if canImport(RealityKit)
import Foundation
import Metal

enum MToonShaderLibraryLoaderError: Error {
    case noMetalDevice
    case unsupportedPlatform
    case resourceMissing(String)
    case loadFailed(String, Error)
    case functionMissing(String)
}

/// Loads the bundled MToon metallib for the platform.
///
/// The metallibs are built offline by scripts/build-mtoon-metallibs.sh because
/// `swift build` does not compile .metal sources.
@MainActor
enum MToonShaderLibraryLoader {
    static var resourceName: String? {
#if os(macOS) && !targetEnvironment(macCatalyst)
        return "MToon-macos"
#elseif os(iOS) && targetEnvironment(simulator)
        return "MToon-iossim"
#elseif os(iOS) && !targetEnvironment(macCatalyst)
        return "MToon-ios"
#else
        // Mac Catalyst and visionOS get no precompiled MToon library, so MToon
        // rendering falls back to UnlitMaterial.
        return nil
#endif
    }

    static var resourceBundle: Bundle { .module }

    // A failure is cached too, so a load that cannot succeed is not retried per material.
    private static var cachedResult: Result<MTLLibrary, Error>?

    static func loadDefault() throws -> MTLLibrary {
        if let cachedResult {
            return try cachedResult.get()
        }
        let result = Result { () throws -> MTLLibrary in
            guard resourceName != nil else {
                throw MToonShaderLibraryLoaderError.unsupportedPlatform
            }
            guard let device = MTLCreateSystemDefaultDevice() else {
                throw MToonShaderLibraryLoaderError.noMetalDevice
            }
            return try load(device: device)
        }
        cachedResult = result
        return try result.get()
    }

    static func load(device: MTLDevice) throws -> MTLLibrary {
        guard let resourceName else {
            throw MToonShaderLibraryLoaderError.unsupportedPlatform
        }
        guard let libraryURL = resourceBundle.url(forResource: resourceName, withExtension: "metallib") else {
            throw MToonShaderLibraryLoaderError.resourceMissing(resourceName)
        }

        do {
            return try device.makeLibrary(URL: libraryURL)
        } catch {
            throw MToonShaderLibraryLoaderError.loadFailed(resourceName, error)
        }
    }
}
#endif
