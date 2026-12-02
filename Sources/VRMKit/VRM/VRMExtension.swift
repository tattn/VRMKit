#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

package extension VRM0.MaterialProperty {
    var vrmShader: Shader? {
        return Shader(rawValue: shader)
    }

    enum Shader: String {
        case mToon = "VRM/MToon"
        case unlitTransparent = "VRM/UnlitTransparent"
        /// Render the glTF material as it is, as written for a material with no
        /// VRM 0.x settings.
        case gltfShader = "VRM_USE_GLTFSHADER"
    }
}
