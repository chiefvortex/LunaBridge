import SwiftUI

enum LunaTheme {
    enum Colors {
        static let ground = Color(red: 0.039, green: 0.039, blue: 0.047)   // #0a0a0c
        static let surface = Color(red: 0.09, green: 0.094, blue: 0.11)   // #17181c
        static let accent = Color(red: 0.910, green: 0.400, blue: 0.102)  // #e8661a
        static let live = Color(red: 0.18, green: 0.80, blue: 0.44)
        static let warning = Color(red: 0.96, green: 0.65, blue: 0.14)
        static let danger = Color(red: 0.92, green: 0.27, blue: 0.25)
    }

    enum Layout {
        static let popoverWidth: CGFloat = 304
        static let stageMinWidth: CGFloat = 320
        static let stageMinHeight: CGFloat = 300
        static let cornerRadius: CGFloat = 14
        static let pillRadius: CGFloat = 999
    }
}

struct PictureGrade: Equatable, Codable {
    var exposure: Float = 0.0        // -1.0 ... +1.0 stops
    var contrast: Float = 1.0        // 0.65 ... 1.50
    var saturation: Float = 1.0      // 0.00 ... 1.60
    var warmth: Float = 0.0          // -0.50 ... +0.50
    var tint: Float = 0.0            // -0.50 ... +0.50
    var sharpness: Float = 0.15      // 0.00 ... 1.00
    var smoothLighting: Bool = true
    var mirrorHorizontal: Bool = false

    static let natural = PictureGrade()
    static let studio = PictureGrade(exposure: 0.12, contrast: 1.08, saturation: 1.06, warmth: 0.04, tint: 0.0, sharpness: 0.25, smoothLighting: true, mirrorHorizontal: false)
    static let cinema = PictureGrade(exposure: -0.05, contrast: 1.18, saturation: 0.92, warmth: 0.10, tint: -0.02, sharpness: 0.18, smoothLighting: true, mirrorHorizontal: false)
    static let vivid = PictureGrade(exposure: 0.05, contrast: 1.15, saturation: 1.32, warmth: 0.03, tint: 0.0, sharpness: 0.30, smoothLighting: true, mirrorHorizontal: false)
    static let flat = PictureGrade(exposure: 0.0, contrast: 0.84, saturation: 0.72, warmth: 0.0, tint: 0.0, sharpness: 0.0, smoothLighting: false, mirrorHorizontal: false)
}
