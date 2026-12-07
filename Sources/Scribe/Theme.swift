import SwiftUI
import AppKit

/// System typography and grouped surfaces shared by the native screens.
enum Theme {
    static func displayTitle(size: CGFloat = 32) -> Font {
        .system(size: size, weight: .bold)
    }

    static let cardRadius: CGFloat = 14
    static let metaLabel: Font = .system(size: 12, weight: .medium)
    static let metaValue: Font = .system(size: 13).monospacedDigit()
    static func isDark(_ appearance: NSAppearance) -> Bool {
        let match = appearance.bestMatch(from: [
            .darkAqua,
            .accessibilityHighContrastDarkAqua,
            .aqua,
            .accessibilityHighContrastAqua
        ])
        return match == .darkAqua || match == .accessibilityHighContrastDarkAqua
    }

    static let paperBackground = Color(nsColor: NSColor(
        name: nil,
        dynamicProvider: { appearance in
            isDark(appearance)
                ? NSColor(calibratedRed: 0.09, green: 0.10, blue: 0.12, alpha: 1)
                : NSColor(calibratedRed: 0.95, green: 0.96, blue: 0.98, alpha: 1)
        }
    ))
    static let cardBackground = Color(nsColor: NSColor(
        name: nil,
        dynamicProvider: { appearance in
            isDark(appearance)
                ? NSColor(calibratedRed: 0.13, green: 0.14, blue: 0.17, alpha: 1)
                : NSColor.white
        }
    ))
}
