import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Jiest

final class ToolsImageProcessingAndEncodingTests: XCTestCase {
    private let processor = CoreImageProcessingService()
    private lazy var encoder = MultiFormatImageEncodingService(imageProcessing: processor)

    // MARK: - Blur Conceal

    func testApplyBlurRectangleAndOvalIntensityAndZeroBorderBleed() throws {
        // High-contrast alternating stripe pattern to measure blur variance reduction cleanly.
        let w = 200, h = 200
        let ctx = ToolsTestFixtures.makeContext(width: w, height: h)
        ctx.setFillColor(BSColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(BSColor.black.cgColor)
        for x in stride(from: 0, to: w, by: 8) {
            ctx.fill(CGRect(x: x, y: 0, width: 4, height: h))
        }
        let striped = ctx.makeImage()!

        let targetRect = CGRect(x: 40, y: 40, width: 120, height: 120)
        let innerSample = CGRect(x: 70, y: 70, width: 60, height: 60)

        let blurLow = try processor.applyBlur(to: striped, in: targetRect, shape: .rectangle, intensity: 1)
        let blurHigh = try processor.applyBlur(to: striped, in: targetRect, shape: .rectangle, intensity: 9)

        let origStd = ToolsTestFixtures.rgbStdDev(in: innerSample, of: striped)
        let lowStd = ToolsTestFixtures.rgbStdDev(in: innerSample, of: blurLow)
        let highStd = ToolsTestFixtures.rgbStdDev(in: innerSample, of: blurHigh)

        XCTAssertGreaterThan(origStd, 100.0)
        XCTAssertLessThan(lowStd, origStd)
        XCTAssertLessThan(highStd, lowStd, "Intensity 9 should obscure significantly more than intensity 1.")

        // Exterior pixels must remain bit-for-bit identical.
        XCTAssertEqual(ToolsTestFixtures.pixel(x: 10, y: 10, in: blurHigh), ToolsTestFixtures.pixel(x: 10, y: 10, in: striped))
        XCTAssertEqual(ToolsTestFixtures.pixel(x: 190, y: 190, in: blurHigh), ToolsTestFixtures.pixel(x: 190, y: 190, in: striped))

        // Oval mask: corner inside bounding rect (outside inscribed ellipse) must stay untouched.
        let blurOval = try processor.applyBlur(to: striped, in: targetRect, shape: .oval, intensity: 8)
        XCTAssertEqual(ToolsTestFixtures.pixel(x: 42, y: 42, in: blurOval), ToolsTestFixtures.pixel(x: 42, y: 42, in: striped))
        XCTAssertLessThan(ToolsTestFixtures.rgbStdDev(in: innerSample, of: blurOval), origStd * 0.5)

        // Edge clamp check: blurring a solid white image touching all 4 borders must NOT bleed black!
        let solidWhite = ToolsTestFixtures.makeSolidImage(width: 100, height: 100, color: .white)
        let blurredEdge = try processor.applyBlur(to: solidWhite, in: CGRect(x: 0, y: 0, width: 100, height: 100), shape: .rectangle, intensity: 9)
        let corner = ToolsTestFixtures.pixel(x: 0, y: 0, in: blurredEdge)
        XCTAssertEqual(corner.r, 255)
        XCTAssertEqual(corner.g, 255)
        XCTAssertEqual(corner.b, 255)
        XCTAssertEqual(corner.a, 255)
    }

    // MARK: - Crisp Square-Tile Mosaic Conceal

    func testApplyMosaicRectangleAndOvalTileUniformityAndGranularityScaling() throws {
        let width = 192
        let height = 192
        let noise = ToolsTestFixtures.makeDeterministicNoiseImage(width: width, height: height, seed: 0x1234ABCD)
        let srcBuf = try XCTUnwrap(ToolsPixelBuffer(cgImage: noise))
        let targetRect = CGRect(x: 16, y: 16, width: 128, height: 128)
        let minX = Int(targetRect.minX)
        let minY = Int(targetRect.minY)
        let maxX = Int(targetRect.maxX)
        let maxY = Int(targetRect.maxY)

        func countSpatialTransitions(in buffer: ToolsPixelBuffer, rect: CGRect, ovalOnly: Bool) -> Int {
            let x0 = Int(rect.minX)
            let y0 = Int(rect.minY)
            let x1 = Int(rect.maxX)
            let y1 = Int(rect.maxY)
            let cx = Double(x0) + Double(x1 - x0) * 0.5
            let cy = Double(y0) + Double(y1 - y0) * 0.5
            let rx = Double(x1 - x0) * 0.5
            let ry = Double(y1 - y0) * 0.5
            func inside(_ x: Int, _ y: Int) -> Bool {
                guard ovalOnly else { return true }
                let dx = (Double(x) + 0.5 - cx) / rx
                let dy = (Double(y) + 0.5 - cy) / ry
                return (dx * dx + dy * dy) <= 1.0
            }

            var transitions = 0
            for y in y0..<y1 {
                for x in x0..<x1 where inside(x, y) {
                    let cur = buffer.pixel(x: x, y: y)
                    if x + 1 < x1 && inside(x + 1, y) && buffer.pixel(x: x + 1, y: y) != cur {
                        transitions += 1
                    }
                    if y + 1 < y1 && inside(x, y + 1) && buffer.pixel(x: x, y: y + 1) != cur {
                        transitions += 1
                    }
                }
            }
            return transitions
        }

        // 1. Rectangle mosaic across granularities 6, 16, 32.
        var rectTransitions: [Int: Int] = [:]
        for granularity in [6, 16, 32] {
            let mosaicImage = try processor.applyMosaic(
                to: noise,
                in: targetRect,
                shape: .rectangle,
                granularity: granularity
            )
            let outBuf = try XCTUnwrap(ToolsPixelBuffer(cgImage: mosaicImage))

            // Every pixel inside each blockSize × blockSize tile anchored at targetRect.origin must share exact uniform color
            // matching the exact integer-rounded RGBA average of the source tile.
            for blockY in stride(from: minY, to: maxY, by: granularity) {
                let yEnd = min(blockY + granularity, maxY)
                for blockX in stride(from: minX, to: maxX, by: granularity) {
                    let xEnd = min(blockX + granularity, maxX)
                    var sumR = 0, sumG = 0, sumB = 0, sumA = 0, count = 0
                    for y in blockY..<yEnd {
                        for x in blockX..<xEnd {
                            let p = srcBuf.pixel(x: x, y: y)
                            sumR += Int(p.r)
                            sumG += Int(p.g)
                            sumB += Int(p.b)
                            sumA += Int(p.a)
                            count += 1
                        }
                    }
                    let half = count / 2
                    let expectedA = min(255, (sumA + half) / count)
                    let expected = ToolsRGBA8Pixel(
                        r: UInt8(min(expectedA, (sumR + half) / count)),
                        g: UInt8(min(expectedA, (sumG + half) / count)),
                        b: UInt8(min(expectedA, (sumB + half) / count)),
                        a: UInt8(expectedA)
                    )
                    let tileLeader = outBuf.pixel(x: blockX, y: blockY)
                    XCTAssertEqual(tileLeader, expected, "Tile (\(blockX),\(blockY)) color should equal exact block average at granularity \(granularity).")
                    for y in blockY..<yEnd {
                        for x in blockX..<xEnd {
                            XCTAssertEqual(
                                outBuf.pixel(x: x, y: y),
                                tileLeader,
                                "Every pixel inside \(granularity)x\(granularity) tile must be strictly uniform."
                            )
                        }
                    }
                }
            }

            // Pixels outside targetRect must stay bit-for-bit untouched.
            for y in 0..<height {
                for x in 0..<width {
                    if x < minX || x >= maxX || y < minY || y >= maxY {
                        XCTAssertEqual(outBuf.pixel(x: x, y: y), srcBuf.pixel(x: x, y: y))
                    }
                }
            }

            rectTransitions[granularity] = countSpatialTransitions(in: outBuf, rect: targetRect, ovalOnly: false)
        }

        XCTAssertLessThan(
            try XCTUnwrap(rectTransitions[32]),
            try XCTUnwrap(rectTransitions[16]),
            "Coarser granularity (32) must have strictly fewer spatial transitions than medium (16)."
        )
        XCTAssertLessThan(
            try XCTUnwrap(rectTransitions[16]),
            try XCTUnwrap(rectTransitions[6]),
            "Medium granularity (16) must have strictly fewer spatial transitions than fine (6)."
        )
        XCTAssertLessThan(
            try XCTUnwrap(rectTransitions[32]),
            try XCTUnwrap(rectTransitions[6]),
            "Coarser granularity (32) must have strictly fewer spatial transitions than fine (6)."
        )

        // 2. Oval mosaic across granularities 6, 16, 32.
        let cx = Double(minX) + Double(maxX - minX) * 0.5
        let cy = Double(minY) + Double(maxY - minY) * 0.5
        let rx = Double(maxX - minX) * 0.5
        let ry = Double(maxY - minY) * 0.5
        func inEllipse(_ x: Int, _ y: Int) -> Bool {
            let dx = (Double(x) + 0.5 - cx) / rx
            let dy = (Double(y) + 0.5 - cy) / ry
            return (dx * dx + dy * dy) <= 1.0
        }

        var ovalTransitions: [Int: Int] = [:]
        for granularity in [6, 16, 32] {
            let ovalMosaic = try processor.applyMosaic(
                to: noise,
                in: targetRect,
                shape: .oval,
                granularity: granularity
            )
            let outBuf = try XCTUnwrap(ToolsPixelBuffer(cgImage: ovalMosaic))

            // Every pixel outside the inscribed ellipse (including bounding-box corners) must stay untouched.
            for y in 0..<height {
                for x in 0..<width {
                    if x < minX || x >= maxX || y < minY || y >= maxY || !inEllipse(x, y) {
                        XCTAssertEqual(outBuf.pixel(x: x, y: y), srcBuf.pixel(x: x, y: y))
                    }
                }
            }

            // Inside each tile, all pixels within the inscribed ellipse must share one uniform color.
            for blockY in stride(from: minY, to: maxY, by: granularity) {
                let yEnd = min(blockY + granularity, maxY)
                for blockX in stride(from: minX, to: maxX, by: granularity) {
                    let xEnd = min(blockX + granularity, maxX)
                    var leader: ToolsRGBA8Pixel?
                    for y in blockY..<yEnd {
                        for x in blockX..<xEnd where inEllipse(x, y) {
                            let px = outBuf.pixel(x: x, y: y)
                            if let first = leader {
                                XCTAssertEqual(px, first, "All in-ellipse pixels of an oval mosaic tile must be uniform.")
                            } else {
                                leader = px
                            }
                        }
                    }
                }
            }

            ovalTransitions[granularity] = countSpatialTransitions(in: outBuf, rect: targetRect, ovalOnly: true)
        }

        XCTAssertLessThan(
            try XCTUnwrap(ovalTransitions[32]),
            try XCTUnwrap(ovalTransitions[6]),
            "Oval mosaic at granularity 32 must have strictly fewer transitions than granularity 6."
        )

        // 3. Zero border dark bleed on solid white full-frame image.
        let solidWhite = ToolsTestFixtures.makeSolidImage(width: 100, height: 100, color: .white)
        let mosaicWhite = try processor.applyMosaic(
            to: solidWhite,
            in: CGRect(x: 0, y: 0, width: 100, height: 100),
            shape: .rectangle,
            granularity: 32
        )
        XCTAssertEqual(ToolsTestFixtures.pixel(x: 0, y: 0, in: mosaicWhite), ToolsRGBA8Pixel(r: 255, g: 255, b: 255, a: 255))
        XCTAssertEqual(ToolsTestFixtures.pixel(x: 99, y: 99, in: mosaicWhite), ToolsRGBA8Pixel(r: 255, g: 255, b: 255, a: 255))

        // 4. Granularity clamping (1 -> 4, 99 -> 48) and invalid rect error.
        let clampedMin = try processor.applyMosaic(to: noise, in: targetRect, shape: .rectangle, granularity: 1)
        let exactMin = try processor.applyMosaic(to: noise, in: targetRect, shape: .rectangle, granularity: 4)
        XCTAssertEqual(ToolsTestFixtures.meanAbsoluteError(between: clampedMin, and: exactMin, in: targetRect), 0.0, accuracy: 0.0001)

        let clampedMax = try processor.applyMosaic(to: noise, in: targetRect, shape: .rectangle, granularity: 99)
        let exactMax = try processor.applyMosaic(to: noise, in: targetRect, shape: .rectangle, granularity: 48)
        XCTAssertEqual(ToolsTestFixtures.meanAbsoluteError(between: clampedMax, and: exactMax, in: targetRect), 0.0, accuracy: 0.0001)

        XCTAssertThrowsError(
            try processor.applyMosaic(to: noise, in: CGRect(x: 500, y: 500, width: 20, height: 20), shape: .rectangle, granularity: 14)
        )

        // 5. applyTextConceal handles .mosaic cleanly without touching exterior pixels.
        let box = CGRect(x: 24, y: 24, width: 48, height: 48)
        let textMosaic = try processor.applyTextConceal(to: noise, textBoxes: [box], mode: .mosaic, intensity: 4)
        let textMosaicBuf = try XCTUnwrap(ToolsPixelBuffer(cgImage: textMosaic))
        XCTAssertEqual(textMosaicBuf.pixel(x: 4, y: 4), srcBuf.pixel(x: 4, y: 4))
        // intensity 4 maps to granularity 20: tile (24..<44, 24..<44) must be uniform!
        let boxTileLeader = textMosaicBuf.pixel(x: 24, y: 24)
        XCTAssertEqual(textMosaicBuf.pixel(x: 43, y: 43), boxTileLeader)
    }

    // MARK: - Smart Erase (Solid + Gradient Backdrops)

    func testApplySmartEraseRemovesTextOnSolidAndGradientBackdrops() throws {
        // 1. Solid backdrop with dark foreground object in the middle.
        let bgBlue = BSColor(r8: 220, g8: 235, b8: 250)
        let solidClean = ToolsTestFixtures.makeSolidImage(width: 240, height: 140, color: bgBlue)
        let solidWithText = ToolsTestFixtures.makeCoreTextImage(
            width: 240,
            height: 140,
            background: bgBlue,
            lines: [(text: "SECRET", topLeftOrigin: CGPoint(x: 55, y: 48), fontSize: 32, color: .black)]
        )
        let eraseRect = CGRect(x: 42, y: 38, width: 156, height: 64)
        let erasedSolid = try processor.applySmartErase(to: solidWithText, in: eraseRect, shape: .rectangle)

        let maeBefore = ToolsTestFixtures.meanAbsoluteError(between: solidWithText, and: solidClean, in: eraseRect)
        let maeAfter = ToolsTestFixtures.meanAbsoluteError(between: erasedSolid, and: solidClean, in: eraseRect)
        XCTAssertGreaterThan(maeBefore, 15.0)
        XCTAssertLessThan(maeAfter, 2.0, "Expected flat UI Smart Erase to restore exact background (MAE=\(maeAfter)).")

        // 2. Smooth horizontal linear gradient backdrop with a black rectangle painted over it.
        let gradClean = ToolsTestFixtures.makeLinearGradientImage(
            width: 240,
            height: 140,
            from: BSColor(r8: 40, g8: 90, b8: 220),
            to: BSColor(r8: 230, g8: 120, b8: 190),
            horizontal: true
        )
        let ctx = ToolsTestFixtures.makeContext(width: 240, height: 140)
        ctx.draw(gradClean, in: CGRect(x: 0, y: 0, width: 240, height: 140))
        ctx.setFillColor(BSColor.black.cgColor)
        ctx.fill(ToolsTestFixtures.cgRect(CGRect(x: 70, y: 45, width: 100, height: 50), height: 140))
        let gradWithObstacle = ctx.makeImage()!

        let gradEraseRect = CGRect(x: 64, y: 40, width: 112, height: 60)
        let erasedGrad = try processor.applySmartErase(to: gradWithObstacle, in: gradEraseRect, shape: .rectangle)
        let gradMAE = ToolsTestFixtures.meanAbsoluteError(between: erasedGrad, and: gradClean, in: gradEraseRect)
        XCTAssertLessThan(gradMAE, 5.0, "Expected gradient Smart Erase to reconstruct linear gradient seamlessly (MAE=\(gradMAE)).")

        // Exterior pixel outside erase rect must stay exact.
        XCTAssertEqual(ToolsTestFixtures.pixel(x: 10, y: 10, in: erasedGrad), ToolsTestFixtures.pixel(x: 10, y: 10, in: gradClean))

        // 3. Oval Smart Erase removes an obstacle inside the ellipse while preserving bounding-box corners outside it.
        let ovalCtx = ToolsTestFixtures.makeContext(width: 240, height: 140)
        ovalCtx.draw(gradClean, in: CGRect(x: 0, y: 0, width: 240, height: 140))
        ovalCtx.setFillColor(BSColor.black.cgColor)
        ovalCtx.fill(ToolsTestFixtures.cgRect(CGRect(x: 92, y: 56, width: 56, height: 28), height: 140))
        // Paint a distinct red marker in the top-left corner of `gradEraseRect` (outside the inscribed ellipse).
        ovalCtx.setFillColor(BSColor.annotationRed.cgColor)
        ovalCtx.fill(ToolsTestFixtures.cgRect(CGRect(x: 64, y: 40, width: 6, height: 6), height: 140))
        let gradOvalInput = ovalCtx.makeImage()!

        let erasedOval = try processor.applySmartErase(to: gradOvalInput, in: gradEraseRect, shape: .oval)
        XCTAssertEqual(ToolsTestFixtures.pixel(x: 65, y: 41, in: erasedOval), ToolsTestFixtures.pixel(x: 65, y: 41, in: gradOvalInput))
        XCTAssertLessThan(
            ToolsTestFixtures.meanAbsoluteError(between: erasedOval, and: gradClean, in: CGRect(x: 92, y: 56, width: 56, height: 28)),
            6.0
        )
    }

    // MARK: - OCR-Targeted Text Conceal (`blurText` & `eraseText`)

    func testApplyTextConcealSelectivelyConcealsTextWhilePreservingAdjacentUI() throws {
        // Image contains BOTH crisp text (left) AND a bright green UI icon block (right) inside the SAME target region.
        let iconRect = CGRect(x: 430, y: 55, width: 90, height: 90)
        let image = ToolsTestFixtures.makeCoreTextImage(
            width: 580,
            height: 200,
            background: .white,
            lines: [
                (text: "PRIVATE 9402", topLeftOrigin: CGPoint(x: 40, y: 75), fontSize: 40, color: .black)
            ],
            coloredRects: [
                (rect: iconRect, color: .annotationGreen)
            ]
        )

        let combinedRegion = CGRect(x: 20, y: 30, width: 530, height: 140)
        let textArea = CGRect(x: 40, y: 70, width: 290, height: 55)

        // 1. `blurText`: text region changes significantly; green UI badge remains 100% untouched!
        let blurredText = try processor.applyTextConceal(
            to: image,
            textBoxes: [combinedRegion],
            mode: .blurText,
            intensity: 7
        )
        let textDiffBlur = ToolsTestFixtures.meanAbsoluteError(between: blurredText, and: image, in: textArea)
        let iconDiffBlur = ToolsTestFixtures.meanAbsoluteError(between: blurredText, and: image, in: iconRect)
        XCTAssertGreaterThan(textDiffBlur, 8.0, "Expected detected text box to be blurred.")
        XCTAssertEqual(iconDiffBlur, 0.0, accuracy: 0.01, "Expected non-text UI icon inside target region to remain untouched.")

        // 2. `eraseText`: text vanishes back to white background; green UI badge remains 100% untouched!
        let erasedText = try processor.applyTextConceal(
            to: image,
            textBoxes: [combinedRegion],
            mode: .eraseText,
            intensity: 7
        )
        let pureWhite = ToolsTestFixtures.makeSolidImage(width: 580, height: 200, color: .white)
        let textResidualAfterErase = ToolsTestFixtures.meanAbsoluteError(between: erasedText, and: pureWhite, in: textArea)
        let iconDiffErase = ToolsTestFixtures.meanAbsoluteError(between: erasedText, and: image, in: iconRect)
        XCTAssertLessThan(textResidualAfterErase, 5.0, "Expected smart-erased text region to match white backdrop.")
        XCTAssertEqual(iconDiffErase, 0.0, accuracy: 0.01, "Expected non-text UI icon to remain untouched during eraseText.")
    }

    // MARK: - Crop, Resize, Downscale 1x, Rotate 90

    func testCropResizeDownscaleAndRotate90() throws {
        // 4-quadrant asymmetric marker image (80x40):
        // TL=Red, TR=Green, BL=Blue, BR=Yellow
        let ctx = ToolsTestFixtures.makeContext(width: 80, height: 40)
        ctx.setFillColor(BSColor(r8: 255, g8: 0, b8: 0).cgColor)
        ctx.fill(ToolsTestFixtures.cgRect(CGRect(x: 0, y: 0, width: 40, height: 20), height: 40))
        ctx.setFillColor(BSColor(r8: 0, g8: 255, b8: 0).cgColor)
        ctx.fill(ToolsTestFixtures.cgRect(CGRect(x: 40, y: 0, width: 40, height: 20), height: 40))
        ctx.setFillColor(BSColor(r8: 0, g8: 0, b8: 255).cgColor)
        ctx.fill(ToolsTestFixtures.cgRect(CGRect(x: 0, y: 20, width: 40, height: 20), height: 40))
        ctx.setFillColor(BSColor(r8: 255, g8: 255, b8: 0).cgColor)
        ctx.fill(ToolsTestFixtures.cgRect(CGRect(x: 40, y: 20, width: 40, height: 20), height: 40))
        let quadrants = ctx.makeImage()!

        // Crop bottom-right yellow quadrant.
        let cropped = try processor.crop(quadrants, to: CGRect(x: 40, y: 20, width: 40, height: 20))
        XCTAssertEqual(cropped.width, 40)
        XCTAssertEqual(cropped.height, 20)
        let yellowPx = ToolsTestFixtures.pixel(x: 10, y: 10, in: cropped)
        XCTAssertEqual(yellowPx, ToolsRGBA8Pixel(r: 255, g: 255, b: 0, a: 255))

        XCTAssertThrowsError(try processor.crop(quadrants, to: .zero))

        // Resize highQuality & nearestNeighbor
        let resizedHQ = try processor.resize(
            quadrants,
            spec: CanvasResizeSpec(targetPixelWidth: 40, targetPixelHeight: 20, maintainAspectRatio: true, interpolation: .highQuality)
        )
        XCTAssertEqual(resizedHQ.width, 40)
        XCTAssertEqual(resizedHQ.height, 20)

        let resizedNN = try processor.resize(
            quadrants,
            spec: CanvasResizeSpec(targetPixelWidth: 160, targetPixelHeight: 80, maintainAspectRatio: false, interpolation: .nearestNeighbor)
        )
        XCTAssertEqual(resizedNN.width, 160)
        XCTAssertEqual(resizedNN.height, 80)
        // Nearest-neighbor keeps razor-sharp boundary between TL red (x=79) and TR green (x=80).
        XCTAssertEqual(ToolsTestFixtures.pixel(x: 79, y: 10, in: resizedNN), ToolsRGBA8Pixel(r: 255, g: 0, b: 0, a: 255))
        XCTAssertEqual(ToolsTestFixtures.pixel(x: 80, y: 10, in: resizedNN), ToolsRGBA8Pixel(r: 0, g: 255, b: 0, a: 255))

        // Downscale 2x -> 1x
        let downscaled = try processor.downscaleTo1x(quadrants, currentScaleFactor: 2.0)
        XCTAssertEqual(downscaled.width, 40)
        XCTAssertEqual(downscaled.height, 20)
        let unchanged1x = try processor.downscaleTo1x(quadrants, currentScaleFactor: 1.0)
        XCTAssertEqual(unchanged1x.width, 80)

        // Rotate 90° CW: TL(Red) moves to TR(39, 0), BL(Blue) moves to TL(0, 0).
        let cw = try processor.rotate90(quadrants, clockwise: true)
        XCTAssertEqual(cw.width, 40)
        XCTAssertEqual(cw.height, 80)
        XCTAssertEqual(ToolsTestFixtures.pixel(x: 35, y: 5, in: cw), ToolsRGBA8Pixel(r: 255, g: 0, b: 0, a: 255))
        XCTAssertEqual(ToolsTestFixtures.pixel(x: 5, y: 5, in: cw), ToolsRGBA8Pixel(r: 0, g: 0, b: 255, a: 255))

        // CW followed by CCW restores exact original pixels.
        let back = try processor.rotate90(cw, clockwise: false)
        XCTAssertEqual(back.width, 80)
        XCTAssertEqual(back.height, 40)
        XCTAssertEqual(ToolsTestFixtures.meanAbsoluteError(between: back, and: quadrants, in: CGRect(x: 0, y: 0, width: 80, height: 40)), 0.0)

        // 4x CW == identity.
        let cw2 = try processor.rotate90(cw, clockwise: true)
        let cw3 = try processor.rotate90(cw2, clockwise: true)
        let cw4 = try processor.rotate90(cw3, clockwise: true)
        XCTAssertEqual(ToolsTestFixtures.meanAbsoluteError(between: cw4, and: quadrants, in: CGRect(x: 0, y: 0, width: 80, height: 40)), 0.0)
    }

    // MARK: - Auto-Crop & Pixel Ruler Edge Detection

    func testDetectAutoCropRectAndElementBounds() {
        // 300x200 white canvas with an exact blue UI box at (60, 40, 140, 90).
        let boxRect = CGRect(x: 60, y: 40, width: 140, height: 90)
        let ctx = ToolsTestFixtures.makeContext(width: 300, height: 200)
        ctx.setFillColor(BSColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
        ctx.setFillColor(BSColor.annotationBlue.cgColor)
        ctx.fill(ToolsTestFixtures.cgRect(boxRect, height: 200))
        let uiImage = ctx.makeImage()!

        // Auto-Crop trims white margin cleanly to the exact box rect.
        let autoCrop = processor.detectAutoCropRect(in: uiImage)
        XCTAssertEqual(autoCrop, boxRect)

        // Uniform solid image returns nil.
        XCTAssertNil(processor.detectAutoCropRect(in: ToolsTestFixtures.makeSolidImage(width: 80, height: 80, color: .white)))

        // Pixel Ruler edge detection inside the UI box snaps to exact box bounds!
        let insideBounds = processor.detectElementBounds(around: CGPoint(x: 110, y: 80), in: uiImage)
        XCTAssertEqual(insideBounds, boxRect)

        // Pixel Ruler edge detection in left whitespace margin measures exact 60px gap from image edge to box!
        let leftGap = processor.detectElementBounds(around: CGPoint(x: 25, y: 80), in: uiImage)
        XCTAssertEqual(leftGap?.minX, 0)
        XCTAssertEqual(leftGap?.width, 60)

        // Out-of-bounds returns nil.
        XCTAssertNil(processor.detectElementBounds(around: CGPoint(x: -5, y: 10), in: uiImage))
    }

    // MARK: - Color Samplers (Tab, Shift+Tab, C)

    func testAllThreeColorSamplers() throws {
        // 100x100 image:
        // - Left half (x 0..<50): pure red (255, 0, 0)
        // - Right half (x 50..<100): pure blue (0, 0, 255)
        // - Small dark text stroke (20, 20, 20) on white patch inside a dedicated 60x60 test image
        let ctx = ToolsTestFixtures.makeContext(width: 100, height: 100)
        ctx.setFillColor(BSColor(r8: 255, g8: 0, b8: 0).cgColor)
        ctx.fill(ToolsTestFixtures.cgRect(CGRect(x: 0, y: 0, width: 50, height: 100), height: 100))
        ctx.setFillColor(BSColor(r8: 0, g8: 0, b8: 255).cgColor)
        ctx.fill(ToolsTestFixtures.cgRect(CGRect(x: 50, y: 0, width: 50, height: 100), height: 100))
        let splitImg = ctx.makeImage()!

        // `Tab` pixel color
        let redSample = try XCTUnwrap(processor.samplePixelColor(at: CGPoint(x: 10, y: 10), in: splitImg))
        XCTAssertEqual(redSample.r8, 255)
        XCTAssertEqual(redSample.g8, 0)
        XCTAssertEqual(redSample.b8, 0)
        XCTAssertNil(processor.samplePixelColor(at: CGPoint(x: 150, y: 10), in: splitImg))

        // `C` average color across 50% red + 50% blue -> (128, 0, 128)
        let avg = try XCTUnwrap(processor.sampleAverageColor(in: CGRect(x: 25, y: 20, width: 50, height: 40), of: splitImg))
        XCTAssertEqual(Int(avg.r8), 128, accuracy: 1)
        XCTAssertEqual(avg.g8, 0)
        XCTAssertEqual(Int(avg.b8), 128, accuracy: 1)

        // `Shift+Tab` darkest text color on light background (white bg + #1A2B3C text bar near cursor)
        let lightCtx = ToolsTestFixtures.makeContext(width: 80, height: 80)
        lightCtx.setFillColor(BSColor.white.cgColor)
        lightCtx.fill(CGRect(x: 0, y: 0, width: 80, height: 80))
        lightCtx.setFillColor(BSColor(r8: 26, g8: 43, b8: 60).cgColor)
        lightCtx.fill(ToolsTestFixtures.cgRect(CGRect(x: 34, y: 36, width: 12, height: 4), height: 80))
        let lightTextImg = lightCtx.makeImage()!

        let sampledDarkText = try XCTUnwrap(
            processor.sampleDarkestTextColor(around: CGPoint(x: 40, y: 40), radius: 10, in: lightTextImg)
        )
        XCTAssertEqual(sampledDarkText.r8, 26)
        XCTAssertEqual(sampledDarkText.g8, 43)
        XCTAssertEqual(sampledDarkText.b8, 60)

        // Dark-mode check: dark background (#1E1E1E) with crisp white text stroke (#F5F5F5) -> selects text, not bg!
        let darkCtx = ToolsTestFixtures.makeContext(width: 80, height: 80)
        darkCtx.setFillColor(BSColor(r8: 30, g8: 30, b8: 30).cgColor)
        darkCtx.fill(CGRect(x: 0, y: 0, width: 80, height: 80))
        darkCtx.setFillColor(BSColor(r8: 245, g8: 245, b8: 245).cgColor)
        darkCtx.fill(ToolsTestFixtures.cgRect(CGRect(x: 36, y: 38, width: 10, height: 3), height: 80))
        let darkTextImg = darkCtx.makeImage()!

        let sampledLightText = try XCTUnwrap(
            processor.sampleDarkestTextColor(around: CGPoint(x: 40, y: 40), radius: 10, in: darkTextImg)
        )
        XCTAssertEqual(sampledLightText.r8, 245)
        XCTAssertEqual(sampledLightText.g8, 245)
        XCTAssertEqual(sampledLightText.b8, 245)
    }

    // MARK: - Smart Auto (PNG/JPEG) Heuristic

    func testShouldPreferPNGDistinguishesUIFromNoiseAndHonorsAlpha() {
        // 1. Flat UI card screenshot -> PNG
        let uiCard = ToolsTestFixtures.makeCoreTextImage(
            width: 320,
            height: 200,
            background: BSColor(r8: 248, g8: 249, b8: 250),
            lines: [(text: "Settings", topLeftOrigin: CGPoint(x: 24, y: 20), fontSize: 22, color: .black)],
            coloredRects: [(rect: CGRect(x: 24, y: 70, width: 120, height: 40), color: .annotationBlue)]
        )
        XCTAssertTrue(processor.shouldPreferPNG(for: uiCard))

        // 2. Noise image WITH transparency -> MUST prefer PNG to preserve alpha!
        var alphaNoise = ToolsPixelBuffer(cgImage: ToolsTestFixtures.makeDeterministicNoiseImage(width: 120, height: 120))!
        alphaNoise.setPixel(x: 5, y: 5, ToolsRGBA8Pixel(r: 0, g: 0, b: 0, a: 0))
        XCTAssertTrue(processor.shouldPreferPNG(for: alphaNoise.makeCGImage()!))

        // 3. Opaque high-entropy noise image -> JPEG
        let opaqueNoise = ToolsTestFixtures.makeDeterministicNoiseImage(width: 160, height: 160)
        XCTAssertFalse(processor.shouldPreferPNG(for: opaqueNoise))
    }

    // MARK: - Animated Compare GIF

    func testCreateCompareGIFProducesValidLoopingMultiFrameGIF() throws {
        let base = ToolsTestFixtures.makeSolidImage(width: 100, height: 80, color: BSColor(r8: 255, g8: 255, b8: 255))
        let overlay = ToolsTestFixtures.makeSolidImage(width: 40, height: 40, color: BSColor(r8: 255, g8: 0, b8: 0))
        let overlayRect = CGRect(x: 30, y: 20, width: 40, height: 40)

        let gifData = try processor.createCompareGIF(
            baseImage: base,
            overlayImage: overlay,
            overlayRect: overlayRect,
            frameDelaySeconds: 0.6
        )

        XCTAssertGreaterThan(gifData.count, 100)
        // Verify GIF magic header ("GIF89a" / "GIF87a").
        XCTAssertTrue(gifData.starts(with: Data("GIF".utf8)))

        let source = try XCTUnwrap(CGImageSourceCreateWithData(gifData as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.gif.identifier)
        let frameCount = CGImageSourceGetCount(source)
        XCTAssertGreaterThanOrEqual(frameCount, 4, "Expected smooth multi-frame animated Compare GIF.")

        // Verify infinite loop property.
        let containerProps = CGImageSourceCopyProperties(source, nil) as? [CFString: Any]
        let gifProps = containerProps?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        XCTAssertEqual((gifProps?[kCGImagePropertyGIFLoopCount] as? NSNumber)?.intValue, 0)

        // Frame 0 shows pure white base at center (50, 40); peak frame shows red overlay at (50, 40).
        let frame0 = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let peakFrame = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, frameCount / 2, nil))
        let px0 = ToolsTestFixtures.pixel(x: 50, y: 40, in: frame0)
        let pxPeak = ToolsTestFixtures.pixel(x: 50, y: 40, in: peakFrame)
        XCTAssertGreaterThan(px0.g, 240)
        XCTAssertGreaterThan(pxPeak.r, 230)
        XCTAssertLessThan(pxPeak.g, 30)
    }

    // MARK: - Multi-Format Encoding, DPI Metadata, Base64, URL Round-Trip

    func testEncodeDecodeAllFormatsAndDPIMetadata() throws {
        let uiImage = ToolsTestFixtures.makeCoreTextImage(
            width: 160,
            height: 120,
            background: BSColor(r8: 245, g8: 247, b8: 250),
            lines: [(text: "DPI", topLeftOrigin: CGPoint(x: 20, y: 20), fontSize: 28, color: .black)],
            coloredRects: [(rect: CGRect(x: 20, y: 65, width: 100, height: 32), color: .annotationBlue)]
        )
        let noiseImage = ToolsTestFixtures.makeDeterministicNoiseImage(width: 160, height: 120)

        // Auto resolves to PNG for UI and JPEG for noise.
        let autoUI = try encoder.encode(uiImage, format: .autoPngJpeg, quality: 0.85, scaleFactor: 2.0, downscaleTo1x: false)
        XCTAssertEqual(autoUI.resolvedFormat, .png)

        let autoNoise = try encoder.encode(noiseImage, format: .autoPngJpeg, quality: 0.85, scaleFactor: 2.0, downscaleTo1x: false)
        XCTAssertEqual(autoNoise.resolvedFormat, .jpeg)

        // Verify ALL 4 concrete formats (PNG, JPEG, WebP, HEIC) for BOTH 2x (144 DPI) and downscaled 1x (72 DPI)!
        let concreteFormats: [ImageExportFormat] = [.png, .jpeg, .webp, .heic]
        for format in concreteFormats {
            // 2x Retina -> 144 DPI, full 160x120 pixels
            let retinaEncoded = try encoder.encode(
                uiImage,
                format: format,
                quality: 0.85,
                scaleFactor: 2.0,
                downscaleTo1x: false
            )
            XCTAssertEqual(retinaEncoded.resolvedFormat, format)
            XCTAssertFalse(retinaEncoded.data.isEmpty)

            let retinaDecoded = try encoder.decodeImage(from: retinaEncoded.data)
            XCTAssertEqual(retinaDecoded.width, 160, "Format \(format) retina width mismatch")
            XCTAssertEqual(retinaDecoded.height, 120, "Format \(format) retina height mismatch")

            let retinaSrc = try XCTUnwrap(CGImageSourceCreateWithData(retinaEncoded.data as CFData, nil))
            let retinaProps = CGImageSourceCopyPropertiesAtIndex(retinaSrc, 0, nil) as? [CFString: Any]
            let retinaDPI = (retinaProps?[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue ?? 0
            XCTAssertEqual(retinaDPI, 144.0, accuracy: 1.5, "Format \(format) should write 144 DPI metadata.")

            // Downscale to 1x -> 72 DPI, 80x60 pixels
            let downscaledEncoded = try encoder.encode(
                uiImage,
                format: format,
                quality: 0.85,
                scaleFactor: 2.0,
                downscaleTo1x: true
            )
            let downscaledDecoded = try encoder.decodeImage(from: downscaledEncoded.data)
            XCTAssertEqual(downscaledDecoded.width, 80, "Format \(format) 1x width mismatch")
            XCTAssertEqual(downscaledDecoded.height, 60, "Format \(format) 1x height mismatch")

            let dsSrc = try XCTUnwrap(CGImageSourceCreateWithData(downscaledEncoded.data as CFData, nil))
            let dsProps = CGImageSourceCopyPropertiesAtIndex(dsSrc, 0, nil) as? [CFString: Any]
            let dsDPI = (dsProps?[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue ?? 0
            XCTAssertEqual(dsDPI, 72.0, accuracy: 1.5, "Format \(format) downscaled should write 72 DPI metadata.")
        }

        // Lossless WebP alpha + exact pixel preservation test!
        let alphaCtx = ToolsTestFixtures.makeContext(width: 48, height: 32)
        alphaCtx.clear(CGRect(x: 0, y: 0, width: 48, height: 32))
        alphaCtx.setFillColor(BSColor(r8: 30, g8: 144, b8: 255, a8: 255).cgColor)
        alphaCtx.fill(ToolsTestFixtures.cgRect(CGRect(x: 8, y: 8, width: 32, height: 16), height: 32))
        let alphaImg = alphaCtx.makeImage()!

        let webpAlpha = try encoder.encode(alphaImg, format: .webp, quality: 0.9, scaleFactor: 2.0, downscaleTo1x: false)
        XCTAssertTrue(webpAlpha.data.starts(with: Data("RIFF".utf8)))
        let decodedWebp = try encoder.decodeImage(from: webpAlpha.data)
        XCTAssertEqual(ToolsTestFixtures.pixel(x: 0, y: 0, in: decodedWebp).a, 0)
        XCTAssertEqual(ToolsTestFixtures.pixel(x: 20, y: 16, in: decodedWebp), ToolsRGBA8Pixel(r: 30, g: 144, b: 255, a: 255))

        // Base64 Data URI round-trip
        let dataURI = try encoder.encodeBase64DataURI(
            uiImage,
            format: .png,
            quality: 1.0,
            scaleFactor: 2.0,
            downscaleTo1x: false
        )
        XCTAssertTrue(dataURI.hasPrefix("data:image/png;base64,"))
        let base64Part = String(dataURI.dropFirst("data:image/png;base64,".count))
        let rawFromBase64 = try XCTUnwrap(Data(base64Encoded: base64Part))
        let decodedFromURI = try encoder.decodeImage(from: rawFromBase64)
        XCTAssertEqual(decodedFromURI.width, 160)
        XCTAssertEqual(decodedFromURI.height, 120)

        // URL round-trip recovers 2.0 scaleFactor from 144 DPI and 1.0 from 72 DPI.
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("jiest-tools-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let retinaURL = tmpDir.appendingPathComponent("retina.png")
        try autoUI.data.write(to: retinaURL)
        let loadedRetina = try encoder.decodeImage(from: retinaURL)
        XCTAssertEqual(loadedRetina.scaleFactor, 2.0)

        let oneXEncoded = try encoder.encode(uiImage, format: .png, quality: 1.0, scaleFactor: 2.0, downscaleTo1x: true)
        let oneXURL = tmpDir.appendingPathComponent("one_x.png")
        try oneXEncoded.data.write(to: oneXURL)
        let loaded1x = try encoder.decodeImage(from: oneXURL)
        XCTAssertEqual(loaded1x.scaleFactor, 1.0)
    }

    @MainActor
    func testToolsModuleFactoryWiresProductionServices() throws {
        let suite = "com.jiest.tests.toolsmodule.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PreferencesStore(userDefaults: defaults)
        let services = ToolsModule.makeServices(preferencesStore: store)

        XCTAssertTrue(services.ocr.supportedLanguages().contains("en-US"))
        let img = ToolsTestFixtures.makeSolidImage(width: 20, height: 20, color: .annotationRed)
        let sampled = try XCTUnwrap(services.imageProcessing.samplePixelColor(at: CGPoint(x: 10, y: 10), in: img))
        XCTAssertEqual(sampled.r8, BSColor.annotationRed.r8)

        let encoded = try services.imageEncoding.encode(img, format: .webp, quality: 0.85, scaleFactor: 2.0, downscaleTo1x: false)
        XCTAssertEqual(encoded.resolvedFormat, .webp)
        XCTAssertFalse(encoded.data.isEmpty)
    }
}
