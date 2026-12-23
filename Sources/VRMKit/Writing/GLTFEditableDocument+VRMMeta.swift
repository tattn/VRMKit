#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

extension GLTFEditableDocument {
#if canImport(CoreGraphics)
    /// Replaces the model's thumbnail with a PNG or a JPEG.
    ///
    /// A VRM 1.0 thumbnail is square, so a 1.0 model refuses any other image. The old
    /// thumbnail is left for ``prune()``, since a material may sample the same image.
    public mutating func setVRMThumbnail(_ image: Data) throws {
        try atomically { document in
            let version = try document.vrmSpecVersion()
            let mediaType = try image.imageMediaType
                ??? ._notSupported("a VRM thumbnail is a PNG or a JPEG, and this image is neither")
            let decoded = try image.decodedImage
                ??? ._dataInconsistent("the thumbnail is not an image this platform decodes")
            if version == .v1 {
                guard decoded.width == decoded.height else {
                    throw VRMError._dataInconsistent(
                        "a VRM 1.0 thumbnail is square, and this one is \(decoded.width)x\(decoded.height)"
                    )
                }
            }

            switch version {
            case .v0:
                let texture = document.appendTexture(image, mediaType: mediaType)
                try document.updateVRMMeta(version) { $0["texture"] = .int(texture) }
            case .v1:
                let imageIndex = document.appendImage(image, mediaType: mediaType)
                try document.updateVRMMeta(version) { $0["thumbnailImage"] = .int(imageIndex) }
            }
        }
    }
#endif

    /// Sets the model's name, which VRM 0.x calls its title. A VRM 1.0 model refuses an
    /// empty one.
    public mutating func setVRMName(_ name: String) throws {
        let version = try vrmSpecVersion()
        if version == .v1 {
            guard !name.isEmpty else {
                throw VRMError._dataInconsistent("a VRM 1.0 model's name is at least one character long")
            }
        }
        try updateVRMMeta(version) { meta in
            switch version {
            case .v0: meta["title"] = .string(name)
            case .v1: meta["name"] = .string(name)
            }
        }
    }

    /// Sets who made the model; VRM 0.x joins the names into its single `meta.author`.
    /// A VRM 1.0 model refuses an empty list or name.
    ///
    /// The license fields have no setter, since they are the distributor's to state.
    public mutating func setVRMAuthors(_ authors: [String]) throws {
        let version = try vrmSpecVersion()
        if version == .v1 {
            guard !authors.isEmpty, authors.allSatisfy({ !$0.isEmpty }) else {
                throw VRMError._dataInconsistent(
                    "a VRM 1.0 model names at least one author, each of at least one character"
                )
            }
        }
        try updateVRMMeta(version) { meta in
            switch version {
            case .v0: meta["author"] = .string(authors.joined(separator: ", "))
            case .v1: meta["authors"] = .strings(authors)
            }
        }
    }

    /// Edits the meta of the VRM extension `version` names in place. A meta that is
    /// not an object is refused rather than replaced.
    private mutating func updateVRMMeta(_ version: VRMSpecVersion, _ body: (inout JSONObject) -> Void) throws {
        try updateRootExtension(version.extensionName) { vrm in
            var meta = try vrm.requiredObject("meta", of: version.extensionName) ?? [:]
            body(&meta)
            vrm["meta"] = .object(meta)
        }
    }
}
