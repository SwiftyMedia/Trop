//
//  ThemePalette.swift
//  Trop
//
//  Created by 686udjie on 18/12/2026.
//

import SwiftUI
import UIKit

/// Material You style colors from one seed: Tonal Spot's tones with more chroma (tone is CIELAB L*)
struct ThemePalette {
    /// The seed as hex, so views can tell palettes apart
    let id: String
    /// Buttons, toggles, selection and links
    let accent: Color
    /// Labels and icons on an accent fill
    let onAccent: Color
    /// Plain screens such as Home, Library and detail pages
    let background: Color
    /// Behind grouped lists such as Settings
    let groupedBackground: Color
    /// Grouped list rows and cards
    let groupedRow: Color
    /// Search fields, placeholders and other neutral fills
    let fill: Color
    /// Chips and secondary buttons, like Material's tonal buttons
    let tonalFill: Color

    init(seed: UIColor) {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0
        seed.getRed(&red, green: &green, blue: &blue, alpha: nil)
        id = String(format: "%02X%02X%02X", Int(red * 255), Int(green * 255), Int(blue * 255))

        let seedLCh = LCh(seed)
        let hue = seedLCh.hue
        // More chroma than Tonal Spot (36, 16, 6), whose surfaces read as plain white or black on iPhone
        let primary = TonalPalette(hue: hue, chroma: min(max(seedLCh.chroma, 48), 56))
        let lightSecondary = TonalPalette(hue: hue, chroma: 32)
        let lightNeutral = TonalPalette(hue: hue, chroma: 16)
        let darkSecondary = TonalPalette(hue: hue, chroma: 24)
        let darkNeutral = TonalPalette(hue: hue, chroma: 14)

        // Dark accent sits at tone 60 rather than Material's 80, so it stays a strong color for links and fills
        accent = Self.color(light: primary.tone(40), dark: primary.tone(60))
        // Tone 50 apart from the accent gives at least 4.5:1, which white on the dark accent misses
        onAccent = Self.color(light: .white, dark: primary.tone(10))
        background = Self.color(light: lightNeutral.tone(95), dark: darkNeutral.tone(8))
        groupedBackground = Self.color(light: lightNeutral.tone(93, chromaScale: 1.12), dark: darkNeutral.tone(8))
        groupedRow = Self.color(light: lightNeutral.tone(98, chromaScale: 0.5), dark: darkNeutral.tone(14, chromaScale: 1.15))
        fill = Self.color(light: lightNeutral.tone(90, chromaScale: 1.12), dark: darkNeutral.tone(20, chromaScale: 1.15))
        // Accent labels on it keep at least 4.5:1 in light mode and 3.4:1 in dark mode
        tonalFill = Self.color(light: lightSecondary.tone(87), dark: darkSecondary.tone(28))
    }

    private static func color(light: UIColor, dark: UIColor) -> Color {
        Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? dark : light })
    }
}

/// One hue and chroma at every tone, with chroma cut back where sRGB can't reach it
private struct TonalPalette {
    let hue: Double
    let chroma: Double

    func tone(_ tone: Double, chromaScale: Double = 1) -> UIColor {
        let wanted = chroma * chromaScale
        if let color = LCh(lightness: tone, chroma: wanted, hue: hue).sRGB { return color }
        var low: Double = 0
        var high = wanted
        for _ in 0..<16 {
            let mid = (low + high) / 2
            if LCh(lightness: tone, chroma: mid, hue: hue).sRGB != nil {
                low = mid
            } else {
                high = mid
            }
        }
        return LCh(lightness: tone, chroma: low, hue: hue).sRGB ?? UIColor(white: tone / 100, alpha: 1)
    }
}

/// CIELAB in polar form, D65 white; hue in radians
private struct LCh {
    let lightness: Double
    let chroma: Double
    let hue: Double

    // D65 white point; its Y is 1
    private static let whiteX = 0.95047
    private static let whiteZ = 1.08883
    private static let epsilon: Double = 216 / 24389
    private static let kappa: Double = 24389 / 27

    init(lightness: Double, chroma: Double, hue: Double) {
        self.lightness = lightness
        self.chroma = chroma
        self.hue = hue
    }

    init(_ color: UIColor) {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0
        color.getRed(&red, green: &green, blue: &blue, alpha: nil)
        let r = Self.linear(Double(red)), g = Self.linear(Double(green)), b = Self.linear(Double(blue))
        let x = (0.4124564 * r + 0.3575761 * g + 0.1804375 * b) / Self.whiteX
        let y = 0.2126729 * r + 0.7151522 * g + 0.0721750 * b
        let z = (0.0193339 * r + 0.1191920 * g + 0.9503041 * b) / Self.whiteZ
        let fx = Self.labF(x), fy = Self.labF(y), fz = Self.labF(z)
        let a = 500 * (fx - fy)
        let bb = 200 * (fy - fz)
        lightness = 116 * fy - 16
        chroma = (a * a + bb * bb).squareRoot()
        hue = atan2(bb, a)
    }

    /// nil when the color is outside sRGB
    var sRGB: UIColor? {
        let a = chroma * cos(hue)
        let b = chroma * sin(hue)
        let fy = (lightness + 16) / 116
        let x = Self.labFInverse(fy + a / 500) * Self.whiteX
        let y = Self.labFInverse(fy)
        let z = Self.labFInverse(fy - b / 200) * Self.whiteZ
        let r = 3.2404542 * x - 1.5371385 * y - 0.4985314 * z
        let g = -0.9692660 * x + 1.8760108 * y + 0.0415560 * z
        let bl = 0.0556434 * x - 0.2040259 * y + 1.0572252 * z
        let range = -0.0001...1.0001
        guard range.contains(r), range.contains(g), range.contains(bl) else { return nil }
        return UIColor(
            red: Self.gamma(min(max(r, 0), 1)),
            green: Self.gamma(min(max(g, 0), 1)),
            blue: Self.gamma(min(max(bl, 0), 1)),
            alpha: 1
        )
    }

    private static func linear(_ value: Double) -> Double {
        value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }

    private static func gamma(_ value: Double) -> Double {
        value <= 0.0031308 ? value * 12.92 : 1.055 * pow(value, 1 / 2.4) - 0.055
    }

    private static func labF(_ t: Double) -> Double {
        t > epsilon ? cbrt(t) : (kappa * t + 16) / 116
    }

    private static func labFInverse(_ t: Double) -> Double {
        let cubed = t * t * t
        return cubed > epsilon ? cubed : (116 * t - 16) / kappa
    }
}
