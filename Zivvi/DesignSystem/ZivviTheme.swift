import AppKit
import SwiftUI

enum ZivviTheme {
    static let workspace = adaptive(light: 0xFBFBFB, dark: 0x181818)
    static let pageBackgroundColor = adaptiveNSColor(light: 0xF4F4F4, dark: 0x202020)
    static let pageBackground = Color(nsColor: pageBackgroundColor)
    static let surface = adaptive(light: 0xFFFFFF, dark: 0x242424)
    static let mutedSurface = adaptive(light: 0xF2F2F2, dark: 0x2B2B2B)
    static let border = adaptive(light: 0xDADADA, dark: 0x484848)
    static let subtleDivider = adaptive(light: 0xE7E7E7, dark: 0x343434)
    static let primaryText = Color(nsColor: primaryTextColor)
    static let secondaryText = adaptive(light: 0x606060, dark: 0xBDBDBD)
    static let tertiaryText = adaptive(light: 0x6E6E6E, dark: 0xA0A0A0)
    static let selected = adaptive(light: 0xE8E8E8, dark: 0x363636)
    static let userMessageSurface = adaptive(light: 0xEEEEEE, dark: 0x303030)
    static let selectionBorder = adaptive(light: 0x858585, dark: 0x888888)
    static let focusBorder = adaptive(light: 0x6C6C6C, dark: 0xA0A0A0)
    static let accentText = adaptive(light: 0x444444, dark: 0xDEDEDE)
    static let controlHover = adaptive(light: 0xEEEEEE, dark: 0x2C2C2C)
    static let prominentControlHover = adaptive(light: 0xE2E2E2, dark: 0x3B3B3B)
    static let pressed = adaptive(light: 0xDFDFDF, dark: 0x404040)
    static let warningText = adaptive(light: 0x805300, dark: 0xF0BB65)
    static let mutedWarningText = adaptive(light: 0x8F6633, dark: 0xD9AD70)
    static let warningSurface = adaptive(light: 0xF5E8CD, dark: 0x423422)
    static let errorText = adaptive(light: 0xAC343F, dark: 0xF38E97)
    static let runningText = adaptive(light: 0x226B51, dark: 0x7AC9A6)
    static let infoText = adaptive(light: 0x245E9E, dark: 0x91BEF8)
    static let draftText = adaptive(light: 0x6844A5, dark: 0xC5AAFA)
    static let sidebarWarningDot = adaptive(light: 0xAC5B00, dark: 0xFFB020)
    static let sidebarRunningDot = adaptive(light: 0x008052, dark: 0x35DB91)
    static let sidebarUnreadDot = adaptive(light: 0x0068D9, dark: 0x65B3FF)
    static let diffAdditionColor = adaptiveNSColor(light: 0x226B51, dark: 0x7AC9A6)
    static let diffDeletionColor = adaptiveNSColor(light: 0xAC343F, dark: 0xF38E97)
    static let diffAdditionBackgroundColor = adaptiveNSColor(light: 0x226B51, dark: 0x7AC9A6, alpha: 0.10)
    static let diffDeletionBackgroundColor = adaptiveNSColor(light: 0xAC343F, dark: 0xF38E97, alpha: 0.10)
    static let diffAddition = Color(nsColor: diffAdditionColor)
    static let diffDeletion = Color(nsColor: diffDeletionColor)
    static let brandYellow = Color(nsColor: rgb(0xFFCC00))
    static let lightningYellow = brandYellow
    static let iconYellowColor = adaptiveNSColor(light: 0xA87900, dark: 0xFFD22B)
    static let iconYellow = Color(nsColor: iconYellowColor)
    static let iconYellowHoverSurface = iconYellow.opacity(0.10)
    static let iconYellowSelectedSurface = iconYellow.opacity(0.16)
    static let brandBadgeText = Color(nsColor: darkInk)

    private static let darkInk = rgb(0x222222)
    private static let primaryTextColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? rgb(0xF2F2F2) : darkInk
    }

    private static let projectTints = [
        infoText, // blue
        draftText, // violet
        adaptive(light: 0x96396C, dark: 0xF2A3CC), // pink
        adaptive(light: 0xA03636, dark: 0xF6A5A5), // red
        adaptive(light: 0x884712, dark: 0xF3B47D), // orange
        adaptive(light: 0x745600, dark: 0xE7C665), // gold
        adaptive(light: 0x38652D, dark: 0xA9CE90), // green
        adaptive(light: 0x14645F, dark: 0x82CEC4), // teal
    ]

    static func projectTint(id: UUID) -> Color {
        // Use a random byte from the persisted ID so the tint never changes on redraw or rename.
        projectTints[Int(id.uuid.0) % projectTints.count]
    }

    static func inputBorder(focused: Bool) -> Color {
        focused ? focusBorder : border
    }

    static func scrollbarThumbColor(active: Bool, increasedContrast: Bool) -> NSColor {
        if increasedContrast { return primaryTextColor }
        return primaryTextColor.withAlphaComponent(active ? 0.38 : 0.18)
    }

    private static func adaptive(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: adaptiveNSColor(light: light, dark: dark))
    }

    private static func adaptiveNSColor(light: UInt32, dark: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(name: nil) { appearance in
            rgb(appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light, alpha: alpha)
        }
    }

    private static func rgb(_ value: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
                green: CGFloat((value >> 8) & 0xFF) / 255,
                blue: CGFloat(value & 0xFF) / 255,
                alpha: alpha)
    }
}
