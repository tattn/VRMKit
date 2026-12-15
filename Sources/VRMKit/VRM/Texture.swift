#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

// https://github.com/KhronosGroup/glTF/blob/master/specification/2.0/README.md#texture

extension GLTF {
    public struct Texture: Decodable, Sendable {
        public let sampler: Int?
        /// Left out for a texture whose image an extension supplies, such as `KHR_texture_basisu`.
        public let source: Int?
        public let name: String?
        public let extensions: JSONValue?
        public let extras: JSONValue?

        /// The image the texture reads: the WebP image `EXT_texture_webp` names over the core
        /// `source`, which is then a PNG or JPEG fallback for readers without WebP.
        public var imageSource: Int? {
            extensions?.dictionaryValue[GLTFExtension.textureWebP.rawValue]?.dictionaryValue["source"]?.indexValue
                ?? source
        }
    }
}
