import Foundation
import VRMKit

/// A 2×2 lossless WebP with an alpha texel, made with `cwebp -lossless -exact`, so a test
/// can point textures at a WebP image without shipping one.
public enum WebPFixture {
    public static let dataURI = "data:image/webp;base64,UklGRjAAAABXRUJQVlA4TCMAAAAvAUAAEB8gEEjeHzqN+RcQFPwfnYCg6LrlImYPwg0YIvofAgA="

    /// Points every texture of a glTF's JSON at the WebP image through `EXT_texture_webp`.
    ///
    /// - Parameter keepsFallback: whether each texture keeps its core `source` as the
    ///   fallback for readers without WebP. Without it the document requires the extension,
    ///   as the extension's spec has it.
    /// - Returns: the index of the WebP image.
    @discardableResult
    package static func pointTextures(of json: inout [String: JSONValue], keepsFallback: Bool) -> Int {
        var images = json.objects("images")
        let webp = images.count
        images.append(["uri": .string(dataURI), "mimeType": .string("image/webp")])
        json.set("images", images)
        json.set("textures", json.objects("textures").map { texture in
            var texture = texture
            var extensions = texture.object("extensions") ?? [:]
            extensions.set(GLTFExtension.textureWebP.rawValue, ["source": .int(webp)] as [String: JSONValue])
            texture.set("extensions", extensions)
            if !keepsFallback {
                texture.removeValue(forKey: "source")
            }
            return texture
        })
        func declare(_ key: String) {
            let names = (json[key]?.arrayValue ?? []).compactMap(\.stringValue)
            json[key] = .strings(names + [GLTFExtension.textureWebP.rawValue])
        }
        declare("extensionsUsed")
        if !keepsFallback {
            declare("extensionsRequired")
        }
        return webp
    }
}
