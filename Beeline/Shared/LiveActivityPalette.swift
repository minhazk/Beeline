import SwiftUI
import UIKit

/// Colours for the Live Activities on the Lock Screen and in the Dynamic Island, which are rendered
/// outside the app, always dark. Shared with the app for its preview of them (`Demo`).
enum Palette {
    static let background = dark(.secondarySystemBackground)
    static let label = dark(.label)
    static let secondaryLabel = dark(.secondaryLabel)
    static let tertiaryLabel = dark(.tertiaryLabel)
    static let hairline = dark(.separator)
    static let live = dark(.systemGreen)
    static let accent = dark(.systemBlue)
    static let warning = dark(.systemOrange)

    private static func dark(_ color: UIColor) -> Color {
        Color(uiColor: UIColor { traits in
            let darkTraits = traits.modifyingTraits { $0.userInterfaceStyle = .dark }
            return color.resolvedColor(with: darkTraits)
        })
    }

    /// A closure in red, delays in orange.
    static func trouble(_ trouble: NextTrainAttributes.ContentState.Trouble) -> Color {
        trouble.severity == "closed" ? dark(.systemRed) : warning
    }

    static func line(_ hex: String?) -> Color? {
        rgb(hex).map { Color(red: $0.r, green: $0.g, blue: $0.b) }
    }

    /// Pale lines (the Circle) take ink on top, not white.
    static func isPale(_ hex: String?) -> Bool {
        guard let c = rgb(hex) else { return false }
        return 0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b > 0.6
    }

    private static func rgb(_ hex: String?) -> (r: Double, g: Double, b: Double)? {
        guard let hex, hex.count == 6, let v = UInt32(hex, radix: 16) else { return nil }
        return (Double((v >> 16) & 0xFF) / 255, Double((v >> 8) & 0xFF) / 255, Double(v & 0xFF) / 255)
    }
}
