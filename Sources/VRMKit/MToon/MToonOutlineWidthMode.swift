#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// How the width of MToon's inverted-hull outline is measured, as
/// `VRMC_materials_mtoon` writes it.
public enum MToonOutlineWidthMode: String, Decodable, Sendable {
    /// No outline, whatever width the material carries.
    case none
    /// Meters of world space, so the outline thickens on screen as the camera
    /// nears it.
    case worldCoordinates
    /// A fraction of the screen height, so the outline keeps one on-screen
    /// thickness at any distance.
    case screenCoordinates
}
