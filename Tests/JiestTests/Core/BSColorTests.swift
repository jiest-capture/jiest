import XCTest
@testable import Jiest

final class BSColorTests: XCTestCase {
    func testHexParsingAndFormatting() {
        let color = BSColor(hex: "#1E90FF")
        XCTAssertNotNil(color)
        XCTAssertEqual(color?.r8, 30)
        XCTAssertEqual(color?.g8, 144)
        XCTAssertEqual(color?.b8, 255)
        XCTAssertEqual(color?.a8, 255)
        XCTAssertEqual(color?.hexString, "#1E90FF")
        XCTAssertEqual(color?.hexLowercaseString, "#1e90ff")
        XCTAssertEqual(color?.hexNoHashString, "1E90FF")
        XCTAssertEqual(color?.rgbString, "rgb(30, 144, 255)")
    }

    func testShortHexAndAlphaHexParsing() {
        let short = BSColor(hex: "0F8")
        XCTAssertEqual(short?.r8, 0)
        XCTAssertEqual(short?.g8, 255)
        XCTAssertEqual(short?.b8, 136)

        let alphaHex = BSColor(hex: "#11223380")
        XCTAssertEqual(alphaHex?.r8, 0x11)
        XCTAssertEqual(alphaHex?.g8, 0x22)
        XCTAssertEqual(alphaHex?.b8, 0x33)
        XCTAssertEqual(alphaHex?.a8, 0x80)
        XCTAssertEqual(alphaHex?.hexWithAlphaString, "#11223380")

        XCTAssertNil(BSColor(hex: "invalid"))
        XCTAssertNil(BSColor(hex: "#12345"))
    }

    func testAllSpecColorCopyFormatsIncludingOKLCHAndSwiftUI() {
        let dodgerBlue = BSColor(r8: 30, g8: 144, b8: 255)
        XCTAssertEqual(ColorCopyFormat.hex.format(dodgerBlue), "#1E90FF")
        XCTAssertEqual(ColorCopyFormat.hexNoHash.format(dodgerBlue), "1E90FF")
        XCTAssertEqual(ColorCopyFormat.rgb.format(dodgerBlue), "rgb(30, 144, 255)")
        XCTAssertEqual(ColorCopyFormat.hsl.format(dodgerBlue), "hsl(210, 100%, 56%)")
        XCTAssertEqual(ColorCopyFormat.swiftUI.format(dodgerBlue), "Color(red: 0.12, green: 0.56, blue: 1.00)")

        let oklch = dodgerBlue.oklchComponents
        XCTAssertEqual(oklch.l, 0.66, accuracy: 0.03)
        XCTAssertEqual(oklch.c, 0.19, accuracy: 0.03)
        XCTAssertEqual(oklch.h, 253, accuracy: 5.0)
        XCTAssertTrue(ColorCopyFormat.oklch.format(dodgerBlue).hasPrefix("oklch("))
    }

    func testWCAG21AndAPCAContrastCalculations() {
        let blackOnWhite = ColorContrastCalculator.evaluate(foreground: .black, background: .white)
        XCTAssertEqual(blackOnWhite.wcagRatio, 21.0, accuracy: 0.01)
        XCTAssertTrue(blackOnWhite.passesAALarge)
        XCTAssertTrue(blackOnWhite.passesAANormal)
        XCTAssertTrue(blackOnWhite.passesAAA)
        XCTAssertGreaterThan(blackOnWhite.apcaLc, 100.0)

        let whiteOnBlack = ColorContrastCalculator.evaluate(foreground: .white, background: .black)
        XCTAssertEqual(whiteOnBlack.wcagRatio, 21.0, accuracy: 0.01)
        XCTAssertLessThan(whiteOnBlack.apcaLc, -100.0)

        let sameColor = ColorContrastCalculator.evaluate(foreground: .white, background: .white)
        XCTAssertEqual(sameColor.wcagRatio, 1.0, accuracy: 0.001)
        XCTAssertFalse(sameColor.passesAALarge)
        XCTAssertFalse(sameColor.passesAANormal)
        XCTAssertFalse(sameColor.passesAAA)
        XCTAssertEqual(sameColor.apcaLc, 0.0, accuracy: 0.001)
    }
}
