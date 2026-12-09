import SwiftUI

enum LunaTheme {
    enum Colors {
        static let ground = Color(red: 0.039, green: 0.039, blue: 0.047)   // #0a0a0c
        static let surface = Color(red: 0.09, green: 0.094, blue: 0.11)   // #17181c
        static let accent = Color(red: 0.910, green: 0.400, blue: 0.102)  // #e8661a
        static let live = Color(red: 0.18, green: 0.80, blue: 0.44)
    }

    enum Layout {
        static let popoverWidth: CGFloat = 304
        static let stageMinWidth: CGFloat = 440
        static let stageMinHeight: CGFloat = 300
        static let cornerRadius: CGFloat = 14
        static let pillRadius: CGFloat = 999
    }
}
