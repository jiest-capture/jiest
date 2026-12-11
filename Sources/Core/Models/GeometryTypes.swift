import AppKit
import CoreGraphics
import Foundation
import SwiftUI

/// Immutable, Codable, Sendable sRGB color representation shared across Capture, Canvas, Tools, and UI.
public struct BSColor: Sendable, Codable, Hashable {
    /// Red channel in 0.0...1.0
    public var red: Double
    /// Green channel in 0.0...1.0
    public var green: Double
    /// Blue channel in 0.0...1.0
    public var blue: Double
    /// Alpha channel in 0.0...1.0
    public var alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1.0) {
        self.red = min(max(red, 0.0), 1.0)
        self.green = min(max(green, 0.0), 1.0)
        self.blue = min(max(blue, 0.0), 1.0)
        self.alpha = min(max(alpha, 0.0), 1.0)
    }

    public init(r8: UInt8, g8: UInt8, b8: UInt8, a8: UInt8 = 255) {
        self.init(
            red: Double(r8) / 255.0,
            green: Double(g8) / 255.0,
            blue: Double(b8) / 255.0,
            alpha: Double(a8) / 255.0
        )
    }

    /// Parses `#RGB`, `#RRGGBB`, or `#RRGGBBAA` (with or without leading `#`).
    public init?(hex: String) {
        let trimmed = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed

        switch raw.count {
        case 3:
            guard let val = UInt32(raw, radix: 16) else { return nil }
            let r = UInt8(((val >> 8) & 0xF) * 17)
            let g = UInt8(((val >> 4) & 0xF) * 17)
            let b = UInt8((val & 0xF) * 17)
            self.init(r8: r, g8: g, b8: b)
        case 6:
            guard let val = UInt32(raw, radix: 16) else { return nil }
            let r = UInt8((val >> 16) & 0xFF)
            let g = UInt8((val >> 8) & 0xFF)
            let b = UInt8(val & 0xFF)
            self.init(r8: r, g8: g, b8: b)
        case 8:
            guard let val = UInt32(raw, radix: 16) else { return nil }
            let r = UInt8((val >> 24) & 0xFF)
            let g = UInt8((val >> 16) & 0xFF)
            let b = UInt8((val >> 8) & 0xFF)
            let a = UInt8(val & 0xFF)
            self.init(r8: r, g8: g, b8: b, a8: a)
        default:
            return nil
        }
    }

    public var r8: UInt8 { UInt8((red * 255.0).rounded()) }
    public var g8: UInt8 { UInt8((green * 255.0).rounded()) }
    public var b8: UInt8 { UInt8((blue * 255.0).rounded()) }
    public var a8: UInt8 { UInt8((alpha * 255.0).rounded()) }

    public var hexString: String {
        String(format: "#%02X%02X%02X", r8, g8, b8)
    }

    public var hexLowercaseString: String {
        String(format: "#%02x%02x%02x", r8, g8, b8)
    }

    public var hexNoHashString: String {
        String(format: "%02X%02X%02X", r8, g8, b8)
    }

    public var hexWithAlphaString: String {
        String(format: "#%02X%02X%02X%02X", r8, g8, b8, a8)
    }

    public var rgbString: String {
        "rgb(\(r8), \(g8), \(b8))"
    }

    public var rgbaString: String {
        let aFormatted = String(format: "%.2f", alpha)
        return "rgba(\(r8), \(g8), \(b8), \(aFormatted))"
    }

    /// Computes HSL (hue in 0...360, saturation 0...100, lightness 0...100).
    public var hslComponents: (h: Int, s: Int, l: Int) {
        let maxC = max(red, green, blue)
        let minC = min(red, green, blue)
        let delta = maxC - minC
        let l = (maxC + minC) / 2.0

        let s: Double = delta == 0 ? 0 : delta / (1.0 - abs(2.0 * l - 1.0))

        let h: Double
        if delta == 0 {
            h = 0
        } else if maxC == red {
            h = 60.0 * (((green - blue) / delta).truncatingRemainder(dividingBy: 6.0))
        } else if maxC == green {
            h = 60.0 * (((blue - red) / delta) + 2.0)
        } else {
            h = 60.0 * (((red - green) / delta) + 4.0)
        }

        let normalizedH = h < 0 ? h + 360.0 : h
        return (
            h: Int(normalizedH.rounded()) % 360,
            s: Int((s * 100.0).rounded()),
            l: Int((l * 100.0).rounded())
        )
    }

    public var hslString: String {
        let c = hslComponents
        return "hsl(\(c.h), \(c.s)%, \(c.l)%)"
    }

    /// Computes OKLCH (L in 0...1, C >= 0, H in 0..<360) via standard sRGB -> Linear -> Oklab conversion.
    public var oklchComponents: (l: Double, c: Double, h: Double) {
        func srgbToLinear(_ channel: Double) -> Double {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        let lr = srgbToLinear(red)
        let lg = srgbToLinear(green)
        let lb = srgbToLinear(blue)

        let l = cbrt(0.4122214708 * lr + 0.5363325363 * lg + 0.0514459929 * lb)
        let m = cbrt(0.2119034982 * lr + 0.6806995451 * lg + 0.1073969566 * lb)
        let s = cbrt(0.0883024619 * lr + 0.2817188376 * lg + 0.6299787005 * lb)

        let okL = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s
        let okA = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s
        let okB = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s

        let chroma = hypot(okA, okB)
        var hue = atan2(okB, okA) * 180.0 / .pi
        if hue < 0 { hue += 360.0 }
        if chroma < 1e-6 { hue = 0 }
        return (l: max(0, min(1, okL)), c: max(0, chroma), h: hue)
    }

    public var oklchString: String {
        let comp = oklchComponents
        return String(format: "oklch(%.2f %.2f %.0f)", comp.l, comp.c, comp.h)
    }

    public var swiftUICodeString: String {
        if alpha >= 0.995 {
            return String(format: "Color(red: %.2f, green: %.2f, blue: %.2f)", red, green, blue)
        }
        return String(format: "Color(red: %.2f, green: %.2f, blue: %.2f, opacity: %.2f)", red, green, blue, alpha)
    }

    public var nsColorCodeString: String {
        String(format: "NSColor(srgbRed: %.2f, green: %.2f, blue: %.2f, alpha: %.2f)", red, green, blue, alpha)
    }

    /// Relative luminance per WCAG 2.1 (0.0 black ... 1.0 white).
    public var relativeLuminance: Double {
        func linearize(_ c: Double) -> Double {
            c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(red) + 0.7152 * linearize(green) + 0.0722 * linearize(blue)
    }

    public var cgColor: CGColor {
        CGColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    public var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    public var swiftUIColor: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }

    public func withAlpha(_ newAlpha: Double) -> BSColor {
        BSColor(red: red, green: green, blue: blue, alpha: newAlpha)
    }

    // MARK: - Presets

    public static let clear = BSColor(red: 0, green: 0, blue: 0, alpha: 0)
    public static let white = BSColor(red: 1, green: 1, blue: 1, alpha: 1)
    public static let black = BSColor(red: 0, green: 0, blue: 0, alpha: 1)
    public static let defaultWindowSolidGray = BSColor(r8: 196, g8: 198, b8: 200) // #C4C6C8
    public static let annotationRed = BSColor(r8: 255, g8: 59, b8: 48)
    public static let annotationOrange = BSColor(r8: 255, g8: 149, b8: 0)
    public static let annotationYellow = BSColor(r8: 255, g8: 204, b8: 0)
    public static let annotationGreen = BSColor(r8: 52, g8: 199, b8: 89)
    public static let annotationBlue = BSColor(r8: 0, g8: 122, b8: 255)
    public static let annotationPurple = BSColor(r8: 175, g8: 82, b8: 222)
    public static let annotationPink = BSColor(r8: 255, g8: 45, b8: 85)
    public static let highlighterYellow = BSColor(r8: 255, g8: 230, b8: 0, a8: 115)

    public static let defaultPalette: [BSColor] = [
        .annotationRed,
        .annotationOrange,
        .annotationYellow,
        .annotationGreen,
        .annotationBlue,
        .annotationPurple,
        .annotationPink,
        .white,
        .black
    ]
}

/// Format choices for copying sampled colors (SPEC §3.2).
public enum ColorCopyFormat: String, Sendable, Codable, CaseIterable, Hashable {
    case hex
    case hexNoHash
    case rgb
    case rgba
    case hsl
    case oklch
    case swiftUI

    public var displayName: String {
        switch self {
        case .hex: return L10n.tr("format.color.hex")
        case .hexNoHash: return L10n.tr("format.color.hex_no_hash")
        case .rgb: return L10n.tr("format.color.rgb")
        case .rgba: return L10n.tr("format.color.rgba")
        case .hsl: return L10n.tr("format.color.hsl")
        case .oklch: return L10n.tr("format.color.oklch")
        case .swiftUI: return L10n.tr("format.color.swiftui")
        }
    }

    public func format(_ color: BSColor) -> String {
        switch self {
        case .hex: return color.hexString
        case .hexNoHash: return color.hexNoHashString
        case .rgb: return color.rgbString
        case .rgba: return color.rgbaString
        case .hsl: return color.hslString
        case .oklch: return color.oklchString
        case .swiftUI: return color.swiftUICodeString
        }
    }
}

/// Contrast evaluation standards supported in the Color Helper (SPEC §3.3).
public enum ContrastStandard: String, Sendable, Codable, CaseIterable, Hashable {
    case wcag21
    case apca

    public var displayName: String {
        switch self {
        case .wcag21: return L10n.tr("contrast.standard.wcag21")
        case .apca: return L10n.tr("contrast.standard.apca")
        }
    }
}

/// Result of comparing foreground (text) and background colors under WCAG 2.1 and APCA.
public struct ColorContrastResult: Sendable, Equatable {
    public let foreground: BSColor
    public let background: BSColor
    public let wcagRatio: Double
    public let apcaLc: Double

    public var passesAALarge: Bool { wcagRatio >= 3.0 }
    public var passesAANormal: Bool { wcagRatio >= 4.5 }
    public var passesAAA: Bool { wcagRatio >= 7.0 }

    public var wcagSummary: String {
        let rating: String
        if passesAAA {
            rating = L10n.tr("contrast.rating.aaa")
        } else if passesAANormal {
            rating = L10n.tr("contrast.rating.aa")
        } else if passesAALarge {
            rating = L10n.tr("contrast.rating.aa_large")
        } else {
            rating = L10n.tr("contrast.rating.fail")
        }
        return String(format: "%.2f:1 (%@)", wcagRatio, rating)
    }

    public var apcaSummary: String {
        String(format: "Lc %.0f", apcaLc)
    }
}

/// Pure WCAG 2.1 & APCA (0.0.98G-4g) color contrast calculator.
public enum ColorContrastCalculator {
    public static func evaluate(foreground: BSColor, background: BSColor) -> ColorContrastResult {
        let l1 = max(foreground.relativeLuminance, background.relativeLuminance)
        let l2 = min(foreground.relativeLuminance, background.relativeLuminance)
        let wcag = (l1 + 0.05) / (l2 + 0.05)
        let apca = computeAPCALc(text: foreground, background: background)
        return ColorContrastResult(
            foreground: foreground,
            background: background,
            wcagRatio: wcag,
            apcaLc: apca
        )
    }

    /// APCA-W3 0.0.98G-4g perceptual lightness contrast (range roughly -108...+106).
    public static func computeAPCALc(text: BSColor, background: BSColor) -> Double {
        let mainTRC = 2.4
        let sRco = 0.2126729
        let sGco = 0.7151522
        let sBco = 0.0721750

        func apcaY(_ color: BSColor) -> Double {
            let y = sRco * pow(color.red, mainTRC)
                + sGco * pow(color.green, mainTRC)
                + sBco * pow(color.blue, mainTRC)
            let blkThrs = 0.022
            let blkClmp = 1.414
            return y > blkThrs ? y : y + pow(blkThrs - y, blkClmp)
        }

        let txtY = apcaY(text)
        let bgY = apcaY(background)

        if abs(bgY - txtY) < 0.0005 { return 0.0 }

        let normBG = 0.56
        let normTXT = 0.57
        let revTXT = 0.62
        let revBG = 0.65
        let scaleBoW = 1.14
        let scaleWoB = 1.14
        let loBoWoffset = 0.027
        let loWoBoffset = 0.027
        let loClip = 0.1

        if bgY > txtY {
            let sapc = (pow(bgY, normBG) - pow(txtY, normTXT)) * scaleBoW
            let output = sapc < loClip ? 0.0 : sapc - loBoWoffset
            return output * 100.0
        } else {
            let sapc = (pow(bgY, revBG) - pow(txtY, revTXT)) * scaleWoB
            let output = sapc > -loClip ? 0.0 : sapc + loWoBoffset
            return output * 100.0
        }
    }
}
