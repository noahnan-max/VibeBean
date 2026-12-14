import SwiftUI
import UIKit

/// VibeBean 2.0 Design System — Warm Ceramic Light × Obsidian Titanium Dark × Single Frank Cobalt.
enum VibeColor {
    static let canvas = adaptive(light: 0xF6F6F3, dark: 0x0A0A0C)
    static let bezelOuter = adaptive(light: 0xECEBE6, dark: 0x16161B)
    static let card = adaptive(light: 0xFFFFFF, dark: 0x151518)
    static let subtle = adaptive(light: 0xF1F0EC, dark: 0x202026)
    static let hairline = adaptive(light: 0xE6E5E0, dark: 0x27272D)
    static let strongLine = adaptive(light: 0xD4D3CC, dark: 0x3A3A44)

    static let ink = adaptive(light: 0x121214, dark: 0xF4F4F5)
    static let inkSecondary = adaptive(light: 0x55555B, dark: 0xA1A1AA)
    static let inkTertiary = adaptive(light: 0x8A8A90, dark: 0x71717A)

    /// Shared brand accent with Frank desktop Scheme B (#1D4ED8 light / #7DA6FF dark).
    static let cobalt = adaptive(light: 0x1D4ED8, dark: 0x7DA6FF)
    static let cobaltTint = adaptive(light: 0x1D4ED8, lightAlpha: 0.10, dark: 0x7DA6FF, darkAlpha: 0.16)

    static let decisionInk = adaptive(light: 0x9A4A06, dark: 0xFBBF24)
    static let decisionTint = adaptive(light: 0xFEF5E7, dark: 0x451A03, darkAlpha: 0.45)

    static let recordingInk = adaptive(light: 0xC81E1E, dark: 0xFCA5A5)
    static let recordingTint = adaptive(light: 0xFEF2F2, dark: 0x450A0A, darkAlpha: 0.50)

    static let settledInk = adaptive(light: 0x0E6B5E, dark: 0x5EEAD4)
    static let settledTint = adaptive(light: 0xECFDF5, dark: 0x134E4A, darkAlpha: 0.45)

    static let obsidianSurface = Color(red: 0x11 / 255.0, green: 0x12 / 255.0, blue: 0x15 / 255.0)
    static let obsidianInk = Color(red: 0xF6 / 255.0, green: 0xF6 / 255.0, blue: 0xF3 / 255.0)
    static let obsidianMuted = Color(red: 0xA1 / 255.0, green: 0xA1 / 255.0, blue: 0xAA / 255.0)
    static let sapphireGlow = Color(red: 0x25 / 255.0, green: 0x63 / 255.0, blue: 0xEB / 255.0)

    static let toastBackground = adaptive(light: 0x141417, dark: 0xF4F4F5)
    static let toastForeground = adaptive(light: 0xF6F6F3, dark: 0x121214)

    private static func adaptive(
        light: UInt32,
        lightAlpha: CGFloat = 1,
        dark: UInt32,
        darkAlpha: CGFloat = 1
    ) -> Color {
        Color(UIColor { traits in
            if traits.userInterfaceStyle == .dark {
                return uiColor(hex: dark, alpha: darkAlpha)
            }
            return uiColor(hex: light, alpha: lightAlpha)
        })
    }

    private static func uiColor(hex: UInt32, alpha: CGFloat) -> UIColor {
        UIColor(
            red: CGFloat((hex >> 16) & 0xFF) / 255.0,
            green: CGFloat((hex >> 8) & 0xFF) / 255.0,
            blue: CGFloat(hex & 0xFF) / 255.0,
            alpha: alpha
        )
    }
}
