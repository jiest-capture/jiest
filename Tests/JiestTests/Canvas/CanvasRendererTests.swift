import CoreGraphics
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers
import XCTest
@testable import Jiest

// MARK: - Recording Mock ImageProcessing & Encoding for Delegation Verification

final class CanvasMockImageProcessing: ImageProcessingServicing, @unchecked Sendable {
    struct Calls: Sendable {
        var blurCount = 0
        var lastBlurIntensity: Int?
        var mosaicCount = 0
        var lastMosaicGranularity: Int?
        var lastMosaicShape: AnnotationShape?
        var smartEraseCount = 0
        var textConcealCount = 0
        var lastTextConcealMode: ConcealMode?
        var lastTextBoxCount = 0
        var autoCropCount = 0
        var downscaleCount = 0
        var compareGIFCount = 0
        var resizeCount = 0
    }

    private let lock = OSAllocatedUnfairLock(initialState: Calls())
    var autoCropReturnRect: CGRect?

    var calls: Calls {
        lock.withLock { $0 }
    }

    func applyBlur(to image: CGImage, in rect: CGRect, shape: AnnotationShape, intensity: Int) throws -> CGImage {
        lock.withLock {
            $0.blurCount += 1
            $0.lastBlurIntensity = intensity
        }
        return fillRect(rect, shape: shape, in: image, with: BSColor(r8: 120, g8: 120, b8: 120))
    }

    func applyMosaic(to image: CGImage, in rect: CGRect, shape: AnnotationShape, granularity: Int) throws -> CGImage {
        lock.withLock {
            $0.mosaicCount += 1
            $0.lastMosaicGranularity = granularity
            $0.lastMosaicShape = shape
        }
        let shade = UInt8(min(220, max(40, granularity * 4)))
        return fillRect(rect, shape: shape, in: image, with: BSColor(r8: shade, g8: shade, b8: shade))
    }

    func applySmartErase(to image: CGImage, in rect: CGRect, shape: AnnotationShape) throws -> CGImage {
        lock.withLock { $0.smartEraseCount += 1 }
        return fillRect(rect, shape: shape, in: image, with: BSColor(r8: 240, g8: 240, b8: 240))
    }

    func applyTextConceal(to image: CGImage, textBoxes: [CGRect], mode: ConcealMode, intensity: Int) throws -> CGImage {
        lock.withLock {
            $0.textConcealCount += 1
            $0.lastTextConcealMode = mode
            $0.lastTextBoxCount = textBoxes.count
        }
        var current = image
        for box in textBoxes {
            current = fillRect(box, shape: .rectangle, in: current, with: BSColor(r8: 90, g8: 90, b8: 95))
        }
        return current
    }

    func crop(_ image: CGImage, to rect: CGRect) throws -> CGImage {
        try CanvasGeometry.cropCGImage(image, to: rect)
    }

    func resize(_ image: CGImage, spec: CanvasResizeSpec) throws -> CGImage {
        lock.withLock { $0.resizeCount += 1 }
        return try CanvasGeometry.resizeCGImage(
            image,
            width: spec.targetPixelWidth,
            height: spec.targetPixelHeight,
            interpolation: spec.interpolation
        )
    }

    func downscaleTo1x(_ image: CGImage, currentScaleFactor: CGFloat) throws -> CGImage {
        lock.withLock { $0.downscaleCount += 1 }
        let w = max(1, Int((CGFloat(image.width) / max(1, currentScaleFactor)).rounded()))
        let h = max(1, Int((CGFloat(image.height) / max(1, currentScaleFactor)).rounded()))
        return try CanvasGeometry.resizeCGImage(image, width: w, height: h, interpolation: .highQuality)
    }

    func rotate90(_ image: CGImage, clockwise: Bool) throws -> CGImage {
        try CanvasGeometry.rotateCGImage(image, by: clockwise ? .deg90 : .deg270)
    }

    func detectAutoCropRect(in image: CGImage) -> CGRect? {
        lock.withLock { $0.autoCropCount += 1 }
        return autoCropReturnRect
    }

    func detectElementBounds(around point: CGPoint, in image: CGImage) -> CGRect? {
        CGRect(x: max(0, point.x - 20), y: max(0, point.y - 10), width: 40, height: 20)
    }

    func samplePixelColor(at point: CGPoint, in image: CGImage) -> BSColor? { nil }
    func sampleDarkestTextColor(around point: CGPoint, radius: Int, in image: CGImage) -> BSColor? { nil }
    func sampleAverageColor(in rect: CGRect, of image: CGImage) -> BSColor? { nil }

    func createCompareGIF(baseImage: CGImage, overlayImage: CGImage, overlayRect: CGRect, frameDelaySeconds: Double) throws -> Data {
        lock.withLock { $0.compareGIFCount += 1 }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.gif.identifier as CFString, 2, nil) else {
            throw JiestError.imageEncodingFailed("GIF dest failed")
        }
        CGImageDestinationAddImage(dest, baseImage, nil)
        CGImageDestinationAddImage(dest, overlayImage, nil)
        CGImageDestinationFinalize(dest)
        return out as Data
    }

    func shouldPreferPNG(for image: CGImage) -> Bool { true }

    private func fillRect(_ rect: CGRect, shape: AnnotationShape, in image: CGImage, with color: BSColor) -> CGImage {
        guard let ctx = CanvasGeometry.makeRGBAContext(width: image.width, height: image.height) else { return image }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let cgRect = CGRect(x: rect.minX, y: CGFloat(image.height) - rect.maxY, width: rect.width, height: rect.height)
        ctx.setFillColor(color.cgColor)
        if shape == .oval {
            ctx.fillEllipse(in: cgRect)
        } else {
            ctx.fill(cgRect)
        }
        return ctx.makeImage() ?? image
    }
}

struct CanvasTestImageEncoding: ImageEncodingServicing {
    func encode(_ image: CGImage, format: ImageExportFormat, quality: Double, scaleFactor: CGFloat, downscaleTo1x: Bool) throws -> (data: Data, resolvedFormat: ImageExportFormat) {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
            throw JiestError.imageEncodingFailed("PNG dest failed")
        }
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
        return (out as Data, .png)
    }

    func encodeBase64DataURI(_ image: CGImage, format: ImageExportFormat, quality: Double, scaleFactor: CGFloat, downscaleTo1x: Bool) throws -> String {
        let enc = try encode(image, format: format, quality: quality, scaleFactor: scaleFactor, downscaleTo1x: downscaleTo1x)
        return "data:image/png;base64,\(enc.data.base64EncodedString())"
    }

    func decodeImage(from data: Data) throws -> CGImage {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw JiestError.imageDecodingFailed("Decode failed")
        }
        return img
    }

    func decodeImage(from url: URL) throws -> (image: CGImage, scaleFactor: CGFloat) {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw JiestError.imageDecodingFailed("URL decode failed")
        }
        return (img, 1.0)
    }
}

// MARK: - Canvas Renderer & Backdrop Unit Tests

final class CanvasRendererTests: XCTestCase {

    // MARK: Test Image & Pixel Inspection Fixtures

    private func makeSolidImage(width: Int = 200, height: Int = 140, color: BSColor = .white) -> CGImage {
        let ctx = CanvasGeometry.makeRGBAContext(width: width, height: height)!
        ctx.setFillColor(color.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    /// 4-quadrant image (top-left Red, top-right Green, bottom-left Blue, bottom-right Yellow) in visual top-left space.
    private func makeFourQuadrantImage(width: Int = 120, height: Int = 80) -> CGImage {
        let ctx = CanvasGeometry.makeRGBAContext(width: width, height: height)!
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)
        let hw = CGFloat(width) * 0.5
        let hh = CGFloat(height) * 0.5
        ctx.setFillColor(BSColor(r8: 255, g8: 0, b8: 0).cgColor); ctx.fill(CGRect(x: 0, y: 0, width: hw, height: hh))
        ctx.setFillColor(BSColor(r8: 0, g8: 255, b8: 0).cgColor); ctx.fill(CGRect(x: hw, y: 0, width: hw, height: hh))
        ctx.setFillColor(BSColor(r8: 0, g8: 0, b8: 255).cgColor); ctx.fill(CGRect(x: 0, y: hh, width: hw, height: hh))
        ctx.setFillColor(BSColor(r8: 255, g8: 255, b8: 0).cgColor); ctx.fill(CGRect(x: hw, y: hh, width: hw, height: hh))
        return ctx.makeImage()!
    }

    private func rgbaAt(x: Int, y: Int, in image: CGImage) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let ctx = CanvasGeometry.makeRGBAContext(width: image.width, height: image.height)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let ptr = ctx.data!.assumingMemoryBound(to: UInt8.self)
        let offset = y * ctx.bytesPerRow + x * 4
        return (ptr[offset], ptr[offset + 1], ptr[offset + 2], ptr[offset + 3])
    }

    private func countDifferentPixels(_ a: CGImage, _ b: CGImage) -> Int {
        guard a.width == b.width && a.height == b.height else { return -1 }
        let w = a.width
        let h = a.height
        let ctxA = CanvasGeometry.makeRGBAContext(width: w, height: h)!
        let ctxB = CanvasGeometry.makeRGBAContext(width: w, height: h)!
        ctxA.draw(a, in: CGRect(x: 0, y: 0, width: w, height: h))
        ctxB.draw(b, in: CGRect(x: 0, y: 0, width: w, height: h))
        let ptrA = ctxA.data!.assumingMemoryBound(to: UInt8.self)
        let ptrB = ctxB.data!.assumingMemoryBound(to: UInt8.self)

        var diffs = 0
        for y in 0..<h {
            for x in 0..<w {
                let oa = y * ctxA.bytesPerRow + x * 4
                let ob = y * ctxB.bytesPerRow + x * 4
                if abs(Int(ptrA[oa]) - Int(ptrB[ob])) > 3
                    || abs(Int(ptrA[oa + 1]) - Int(ptrB[ob + 1])) > 3
                    || abs(Int(ptrA[oa + 2]) - Int(ptrB[ob + 2])) > 3
                    || abs(Int(ptrA[oa + 3]) - Int(ptrB[ob + 3])) > 3 {
                    diffs += 1
                }
            }
        }
        return diffs
    }

    private func makeRenderer(mock: CanvasMockImageProcessing = CanvasMockImageProcessing()) -> (CanvasRenderer, CanvasMockImageProcessing) {
        let renderer = CanvasRenderer(imageProcessing: mock, imageEncoding: CanvasTestImageEncoding())
        return (renderer, mock)
    }

    // MARK: - 1. All 13 Annotation Types Rendering

    func testArrowVariantsCurvedAndHandDrawnDeterminism() throws {
        let (renderer, _) = makeRenderer()
        let base = makeSolidImage(width: 240, height: 160, color: .white)

        for arrowType in ArrowType.allCases {
            let straight = Annotation(
                kind: .arrow(start: CGPoint(x: 20, y: 80), end: CGPoint(x: 200, y: 80), controlPoint: nil),
                style: AnnotationStyle(strokeColor: .annotationRed, sizeLevel: 3, arrowType: arrowType)
            )
            let rendered = try renderer.renderAnnotations(on: base, annotations: [straight], scaleFactor: 1.0)
            XCTAssertGreaterThan(countDifferentPixels(base, rendered), 100, "Arrow \(arrowType) should draw visibly")
        }

        // Curved arch differs from straight
        let straight = Annotation(
            kind: .arrow(start: CGPoint(x: 20, y: 120), end: CGPoint(x: 220, y: 120), controlPoint: nil),
            style: AnnotationStyle(strokeColor: .annotationBlue, sizeLevel: 3, arrowType: .shape)
        )
        let curved = Annotation(
            kind: .arrow(start: CGPoint(x: 20, y: 120), end: CGPoint(x: 220, y: 120), controlPoint: CGPoint(x: 120, y: 20)),
            style: AnnotationStyle(strokeColor: .annotationBlue, sizeLevel: 3, arrowType: .shape)
        )
        let imgStraight = try renderer.renderAnnotations(on: base, annotations: [straight], scaleFactor: 1.0)
        let imgCurved = try renderer.renderAnnotations(on: base, annotations: [curved], scaleFactor: 1.0)
        XCTAssertGreaterThan(countDifferentPixels(imgStraight, imgCurved), 150)

        // Hand-drawn determinism & seed variation
        let handA1 = Annotation(
            kind: .arrow(start: CGPoint(x: 20, y: 80), end: CGPoint(x: 210, y: 80), controlPoint: nil),
            style: AnnotationStyle(strokeColor: .annotationRed, sizeLevel: 3, arrowType: .line, isHandDrawn: true, handDrawnSeed: 777)
        )
        let handA2 = handA1
        var handB = handA1
        handB.style.handDrawnSeed = 999

        let renderA1 = try renderer.renderAnnotations(on: base, annotations: [handA1], scaleFactor: 1.0)
        let renderA2 = try renderer.renderAnnotations(on: base, annotations: [handA2], scaleFactor: 1.0)
        let renderB = try renderer.renderAnnotations(on: base, annotations: [handB], scaleFactor: 1.0)
        XCTAssertEqual(countDifferentPixels(renderA1, renderA2), 0, "Same handDrawnSeed must render deterministically")
        XCTAssertGreaterThan(countDifferentPixels(renderA1, renderB), 10, "Different handDrawnSeed must produce distinct wobble")
    }

    func testLineRectangleOvalFillModesAndHandDrawn() throws {
        let (renderer, _) = makeRenderer()
        let base = makeSolidImage(width: 200, height: 140, color: .white)

        // Solid vs Dashed line
        let solidLine = Annotation(
            kind: .line(start: CGPoint(x: 20, y: 70), end: CGPoint(x: 180, y: 70)),
            style: AnnotationStyle(strokeColor: .annotationBlue, sizeLevel: 2, lineStyle: .solid)
        )
        let dashedLine = Annotation(
            kind: .line(start: CGPoint(x: 20, y: 70), end: CGPoint(x: 180, y: 70)),
            style: AnnotationStyle(strokeColor: .annotationBlue, sizeLevel: 2, lineStyle: .dashed)
        )
        let imgSolid = try renderer.renderAnnotations(on: base, annotations: [solidLine], scaleFactor: 1.0)
        let imgDashed = try renderer.renderAnnotations(on: base, annotations: [dashedLine], scaleFactor: 1.0)
        XCTAssertGreaterThan(countDifferentPixels(imgSolid, imgDashed), 40)

        // Rectangle: transparent leaves center white, opaque fills center red
        let rectBounds = CGRect(x: 40, y: 30, width: 120, height: 80)
        let rectTransparent = Annotation(
            kind: .rectangle(rect: rectBounds),
            style: AnnotationStyle(strokeColor: .annotationRed, sizeLevel: 2, fillMode: .transparent)
        )
        let rectOpaque = Annotation(
            kind: .rectangle(rect: rectBounds),
            style: AnnotationStyle(strokeColor: .annotationRed, sizeLevel: 2, fillMode: .opaque)
        )
        let imgRectTrans = try renderer.renderAnnotations(on: base, annotations: [rectTransparent], scaleFactor: 1.0)
        let imgRectOpaque = try renderer.renderAnnotations(on: base, annotations: [rectOpaque], scaleFactor: 1.0)

        let centerTrans = rgbaAt(x: 100, y: 70, in: imgRectTrans)
        XCTAssertEqual(centerTrans.r, 255)
        XCTAssertEqual(centerTrans.g, 255)
        XCTAssertEqual(centerTrans.b, 255)

        let centerOpaque = rgbaAt(x: 100, y: 70, in: imgRectOpaque)
        XCTAssertGreaterThan(Int(centerOpaque.r), 220)
        XCTAssertLessThan(Int(centerOpaque.g), 90)

        // Oval translucent hand-drawn
        let oval = Annotation(
            kind: .oval(rect: rectBounds),
            style: AnnotationStyle(strokeColor: .annotationPurple, sizeLevel: 3, fillMode: .translucent, isHandDrawn: true, handDrawnSeed: 12)
        )
        let imgOval = try renderer.renderAnnotations(on: base, annotations: [oval], scaleFactor: 1.0)
        XCTAssertGreaterThan(countDifferentPixels(base, imgOval), 200)
    }

    func testTextFreehandSingleDotAndHighlighter() throws {
        let (renderer, _) = makeRenderer()
        let base = makeSolidImage(width: 240, height: 140, color: .white)

        // Text across all 3 fill modes + hand-drawn
        for mode in AnnotationFillMode.allCases {
            let txt = Annotation(
                kind: .text(origin: CGPoint(x: 20, y: 20), boxSize: CGSize(width: 180, height: 60), content: "Hello\nJiest"),
                style: AnnotationStyle(strokeColor: .annotationBlue, sizeLevel: 3, fillMode: mode, isHandDrawn: mode == .translucent)
            )
            let out = try renderer.renderAnnotations(on: base, annotations: [txt], scaleFactor: 1.0)
            XCTAssertGreaterThan(countDifferentPixels(base, out), 80, "Text fill mode \(mode) should render visibly")
        }

        // Freehand single-click dot
        let dot = Annotation(
            kind: .freehand(points: [CGPoint(x: 100, y: 70)]),
            style: AnnotationStyle(strokeColor: .annotationRed, sizeLevel: 4)
        )
        let dotImg = try renderer.renderAnnotations(on: base, annotations: [dot], scaleFactor: 1.0)
        let dotPx = rgbaAt(x: 100, y: 70, in: dotImg)
        XCTAssertGreaterThan(Int(dotPx.r), 200)
        XCTAssertLessThan(Int(dotPx.g), 100)

        // Highlighter tints white pixels yellow while staying translucent
        let hi = Annotation(
            kind: .highlighter(points: [CGPoint(x: 20, y: 70), CGPoint(x: 180, y: 70)]),
            style: AnnotationStyle(strokeColor: .highlighterYellow, sizeLevel: 4)
        )
        let hiImg = try renderer.renderAnnotations(on: base, annotations: [hi], scaleFactor: 1.0)
        let hiPx = rgbaAt(x: 100, y: 70, in: hiImg)
        XCTAssertGreaterThan(Int(hiPx.r), 230)
        XCTAssertGreaterThan(Int(hiPx.g), 210)
        XCTAssertLessThan(Int(hiPx.b), 200)
    }

    func testConcealDelegationToToolsForAllFourModes() throws {
        let mock = CanvasMockImageProcessing()
        let (renderer, _) = makeRenderer(mock: mock)
        let base = makeSolidImage(width: 200, height: 140, color: .white)
        let rect = CGRect(x: 20, y: 20, width: 80, height: 50)

        let blur = Annotation(
            kind: .conceal(rect: rect, mode: .blur, shape: .rectangle, textBoxes: nil),
            style: AnnotationStyle(concealIntensity: 7)
        )
        let erase = Annotation(
            kind: .conceal(rect: rect, mode: .erase, shape: .oval, textBoxes: nil),
            style: AnnotationStyle()
        )
        let blurText = Annotation(
            kind: .conceal(rect: rect, mode: .blurText, shape: .rectangle, textBoxes: [CGRect(x: 25, y: 25, width: 30, height: 12)]),
            style: AnnotationStyle(concealIntensity: 6)
        )
        let eraseText = Annotation(
            kind: .conceal(rect: rect, mode: .eraseText, shape: .rectangle, textBoxes: [CGRect(x: 25, y: 40, width: 35, height: 12)]),
            style: AnnotationStyle()
        )

        let out = try renderer.renderAnnotations(on: base, annotations: [blur, erase, blurText, eraseText], scaleFactor: 1.0)
        XCTAssertGreaterThan(countDifferentPixels(base, out), 100)
        XCTAssertEqual(mock.calls.blurCount, 1)
        XCTAssertEqual(mock.calls.lastBlurIntensity, 7)
        XCTAssertEqual(mock.calls.smartEraseCount, 1)
        XCTAssertEqual(mock.calls.textConcealCount, 2)
        XCTAssertEqual(mock.calls.lastTextConcealMode, .eraseText)
        XCTAssertEqual(mock.calls.lastTextBoxCount, 1)
    }

    func testMultipleSpotlightsUnionCutoutWithoutDoubleDimming() throws {
        let (renderer, _) = makeRenderer()
        let base = makeSolidImage(width: 200, height: 140, color: .white)

        let s1 = Annotation(
            kind: .spotlight(rect: CGRect(x: 20, y: 20, width: 50, height: 50), shape: .rectangle),
            style: AnnotationStyle(sizeLevel: 0, spotlightDimness: 8)
        )
        let s2 = Annotation(
            kind: .spotlight(rect: CGRect(x: 120, y: 60, width: 50, height: 50), shape: .oval),
            style: AnnotationStyle(sizeLevel: 0, spotlightDimness: 8)
        )

        let out = try renderer.renderAnnotations(on: base, annotations: [s1, s2], scaleFactor: 1.0)

        // Inside spotlight 1: full bright white
        let px1 = rgbaAt(x: 45, y: 45, in: out)
        XCTAssertEqual(px1.r, 255)
        XCTAssertEqual(px1.g, 255)

        // Inside spotlight 2: ALSO full bright white (no double-dimming!)
        let px2 = rgbaAt(x: 145, y: 85, in: out)
        XCTAssertEqual(px2.r, 255)
        XCTAssertEqual(px2.g, 255)

        // Outside both spotlights: dimmed to ~20% luminance (dimness 8 = 80% black overlay -> ~51)
        let outside = rgbaAt(x: 5, y: 5, in: out)
        XCTAssertLessThan(Int(outside.r), 70)
    }

    func testCounterMagnifierRulerAndImageOverlay() throws {
        let (renderer, _) = makeRenderer()
        let base = makeFourQuadrantImage(width: 200, height: 140)

        // Counter with pointer nub
        let counter = Annotation(
            kind: .counter(position: CGPoint(x: 50, y: 50), label: "7", pointerAngleRadians: 0, pointerVisible: true),
            style: AnnotationStyle(strokeColor: .annotationRed, sizeLevel: 2)
        )
        let imgCounter = try renderer.renderAnnotations(on: base, annotations: [counter], scaleFactor: 1.0)
        XCTAssertGreaterThan(countDifferentPixels(base, imgCounter), 200)

        // Magnifier sampling top-left Red quadrant and offsetting callout into bottom-right Yellow quadrant
        let magnifier = Annotation(
            kind: .magnifier(
                sourceCenter: CGPoint(x: 30, y: 30),
                sourceRadius: 15,
                calloutCenter: CGPoint(x: 150, y: 105),
                calloutRadius: 30
            ),
            style: AnnotationStyle(strokeColor: .white, sizeLevel: 2, magnifierZoomFactor: 2.0)
        )
        let imgMag = try renderer.renderAnnotations(on: base, annotations: [magnifier], scaleFactor: 1.0)
        let magnifiedCenter = rgbaAt(x: 150, y: 105, in: imgMag)
        // Callout center should show Red from top-left quadrant instead of Yellow!
        XCTAssertGreaterThan(Int(magnifiedCenter.r), 220)
        XCTAssertLessThan(Int(magnifiedCenter.g), 40)

        // Ruler (PX and PT)
        let rulerPX = Annotation(
            kind: .ruler(start: CGPoint(x: 20, y: 40), end: CGPoint(x: 160, y: 40), unit: .pixels),
            style: AnnotationStyle(strokeColor: .annotationRed)
        )
        let imgRuler = try renderer.renderAnnotations(on: base, annotations: [rulerPX], scaleFactor: 2.0)
        XCTAssertGreaterThan(countDifferentPixels(base, imgRuler), 150)

        // Image overlay (opaque vs semi-transparent)
        let greenPatch = makeSolidImage(width: 40, height: 40, color: BSColor(r8: 0, g8: 255, b8: 0))
        let encoded = try CanvasTestImageEncoding().encode(greenPatch, format: .png, quality: 1, scaleFactor: 1, downscaleTo1x: false)
        let whiteBase = makeSolidImage(width: 100, height: 100, color: .white)

        let opaqueOverlay = Annotation(
            kind: .imageOverlay(rect: CGRect(x: 30, y: 30, width: 40, height: 40), pngData: encoded.data, isSemiTransparent: false, cornerRadius: 0)
        )
        let semiOverlay = Annotation(
            kind: .imageOverlay(rect: CGRect(x: 30, y: 30, width: 40, height: 40), pngData: encoded.data, isSemiTransparent: true, cornerRadius: 0)
        )
        let imgOpaqueOv = try renderer.renderAnnotations(on: whiteBase, annotations: [opaqueOverlay], scaleFactor: 1.0)
        let imgSemiOv = try renderer.renderAnnotations(on: whiteBase, annotations: [semiOverlay], scaleFactor: 1.0)

        let pxOpaque = rgbaAt(x: 50, y: 50, in: imgOpaqueOv)
        let pxSemi = rgbaAt(x: 50, y: 50, in: imgSemiOv)
        XCTAssertLessThan(Int(pxOpaque.r), 10)
        XCTAssertGreaterThan(Int(pxSemi.r), 100, "Semi-transparent overlay should blend 50% with white base")
    }

    // MARK: - 2. Backdrop Beautifier (All Modes, All 10 Aspect Ratios, All 5 Sliders, Auto-Crop)

    func testBackdropAllModesGradientsWallpaperBlurAndSliders() throws {
        let (renderer, _) = makeRenderer()
        let base = makeSolidImage(width: 120, height: 80, color: BSColor(r8: 30, g8: 40, b8: 55))

        // Solid mode + outerRadius corner transparency
        let solidRounded = BackdropConfig(
            isEnabled: true,
            mode: .solid,
            solidColor: BSColor(r8: 10, g8: 180, b8: 90),
            padding: 12,
            shadow: 20,
            inset: 10,
            outerRadius: 18,
            innerRadius: 14
        )
        let outSolid = try renderer.renderBackdrop(around: base, backdrop: solidRounded, scaleFactor: 1.0)
        XCTAssertGreaterThan(outSolid.width, base.width)
        XCTAssertGreaterThan(outSolid.height, base.height)
        // Corner (0, 0) outside outerRadius should be transparent
        XCTAssertEqual(rgbaAt(x: 0, y: 0, in: outSolid).a, 0)

        // outerRadius = 0 makes corner (0, 0) opaque with solid color
        var solidSharp = solidRounded
        solidSharp.outerRadius = 0
        let outSharp = try renderer.renderBackdrop(around: base, backdrop: solidSharp, scaleFactor: 1.0)
        let sharpCorner = rgbaAt(x: 0, y: 0, in: outSharp)
        XCTAssertEqual(sharpCorner.a, 255)
        XCTAssertGreaterThan(Int(sharpCorner.g), 150)

        // All 4 Colormix gradient types + deterministic mesh seed variation
        for gradType in BackdropGradientType.allCases {
            let cfg = BackdropConfig(
                isEnabled: true,
                mode: .colormix,
                gradientType: gradType,
                gradientFrom: .annotationBlue,
                gradientTo: .annotationPink,
                gradientSeed: 42
            )
            let out = try renderer.renderBackdrop(around: base, backdrop: cfg, scaleFactor: 1.0)
            XCTAssertGreaterThan(out.width, base.width, "Gradient \(gradType) should render padded backdrop")
        }

        let mesh1 = try renderer.renderBackdrop(
            around: base,
            backdrop: BackdropConfig(isEnabled: true, mode: .colormix, gradientType: .mesh, gradientSeed: 10),
            scaleFactor: 1.0
        )
        let mesh2 = try renderer.renderBackdrop(
            around: base,
            backdrop: BackdropConfig(isEnabled: true, mode: .colormix, gradientType: .mesh, gradientSeed: 9999),
            scaleFactor: 1.0
        )
        XCTAssertGreaterThan(countDifferentPixels(mesh1, mesh2), 500)

        // Image mode: built-in wallpaper preset + custom image URL + blur 0 vs 6
        let wallClean = try renderer.renderBackdrop(
            around: base,
            backdrop: BackdropConfig(isEnabled: true, mode: .image, wallpaperPresetID: "sunset", imageBlur: 0),
            scaleFactor: 1.0
        )
        let wallBlurred = try renderer.renderBackdrop(
            around: base,
            backdrop: BackdropConfig(isEnabled: true, mode: .image, wallpaperPresetID: "sunset", imageBlur: 6),
            scaleFactor: 1.0
        )
        XCTAssertEqual(wallClean.width, wallBlurred.width)
        XCTAssertGreaterThan(countDifferentPixels(wallClean, wallBlurred), 50)

        // Custom wallpaper file URL
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("bs-wallpaper-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let customImg = makeFourQuadrantImage(width: 64, height: 64)
        let customData = try CanvasTestImageEncoding().encode(customImg, format: .png, quality: 1, scaleFactor: 1, downscaleTo1x: false).data
        try customData.write(to: tempURL)
        let wallCustom = try renderer.renderBackdrop(
            around: base,
            backdrop: BackdropConfig(isEnabled: true, mode: .image, customImageURL: tempURL, imageBlur: 2, outerRadius: 0),
            scaleFactor: 1.0
        )
        XCTAssertGreaterThan(wallCustom.width, base.width)
        XCTAssertEqual(rgbaAt(x: 0, y: 0, in: wallCustom).a, 255)
    }

    func testBackdropAllTenAspectRatiosAndAutoCrop() throws {
        let mock = CanvasMockImageProcessing()
        mock.autoCropReturnRect = CGRect(x: 10, y: 10, width: 100, height: 60)
        let (renderer, _) = makeRenderer(mock: mock)
        let base = makeSolidImage(width: 120, height: 80, color: .white)

        for preset in BackdropAspectRatio.allCases {
            let cfg = BackdropConfig(
                isEnabled: true,
                mode: .solid,
                padding: 8,
                shadow: 10,
                inset: 4,
                outerRadius: 0,
                innerRadius: 4,
                aspectRatio: preset
            )
            let out = try renderer.renderBackdrop(around: base, backdrop: cfg, scaleFactor: 1.0)
            if let expected = preset.numericRatio {
                let actual = CGFloat(out.width) / CGFloat(out.height)
                XCTAssertEqual(actual, expected, accuracy: 0.02, "Aspect ratio preset \(preset.displayName) mismatch")
            } else {
                XCTAssertGreaterThan(out.width, base.width)
            }
        }

        // Auto-crop delegation shrinks base before padding
        let noAutoCrop = try renderer.renderBackdrop(
            around: base,
            backdrop: BackdropConfig(isEnabled: true, mode: .solid, padding: 4, inset: 0, aspectRatio: .reset, autoCrop: false),
            scaleFactor: 1.0
        )
        let withAutoCrop = try renderer.renderBackdrop(
            around: base,
            backdrop: BackdropConfig(isEnabled: true, mode: .solid, padding: 4, inset: 0, aspectRatio: .reset, autoCrop: true),
            scaleFactor: 1.0
        )
        XCTAssertEqual(mock.calls.autoCropCount, 1)
        XCTAssertLessThan(withAutoCrop.width, noAutoCrop.width)
        XCTAssertLessThan(withAutoCrop.height, noAutoCrop.height)
    }

    // MARK: - 3. Document Rotation Pixel Accuracy, Crop, Extended Canvas (6,000pt Clamp) & Downscale

    func testImageRotationFourQuadrantsExactPixelMapping() throws {
        let base = makeFourQuadrantImage(width: 120, height: 80)

        let rot90 = try CanvasGeometry.rotateCGImage(base, by: .deg90)
        XCTAssertEqual(rot90.width, 80)
        XCTAssertEqual(rot90.height, 120)
        // Old TL (Red) -> new TR (x=70, y=10)
        let tr90 = rgbaAt(x: 70, y: 10, in: rot90)
        XCTAssertEqual(tr90.r, 255); XCTAssertEqual(tr90.g, 0); XCTAssertEqual(tr90.b, 0)
        // Old BL (Blue) -> new TL (x=10, y=10)
        let tl90 = rgbaAt(x: 10, y: 10, in: rot90)
        XCTAssertEqual(tl90.r, 0); XCTAssertEqual(tl90.g, 0); XCTAssertEqual(tl90.b, 255)

        let rot180 = try CanvasGeometry.rotateCGImage(base, by: .deg180)
        XCTAssertEqual(rot180.width, 120)
        XCTAssertEqual(rot180.height, 80)
        // Old TL (Red) -> new BR (x=110, y=70)
        let br180 = rgbaAt(x: 110, y: 70, in: rot180)
        XCTAssertEqual(br180.r, 255); XCTAssertEqual(br180.g, 0); XCTAssertEqual(br180.b, 0)

        let rot270 = try CanvasGeometry.rotateCGImage(base, by: .deg270)
        XCTAssertEqual(rot270.width, 80)
        XCTAssertEqual(rot270.height, 120)
        // Old TL (Red) -> new BL (x=10, y=110)
        let bl270 = rgbaAt(x: 10, y: 110, in: rot270)
        XCTAssertEqual(bl270.r, 255); XCTAssertEqual(bl270.g, 0); XCTAssertEqual(bl270.b, 0)

        // 4x90° CW == pixel-identical to original
        var chained = base
        for _ in 0..<4 {
            chained = try CanvasGeometry.rotateCGImage(chained, by: .deg90)
        }
        XCTAssertEqual(countDifferentPixels(base, chained), 0)
    }

    func testExtendedCanvasAutoExpansionAnd6000ptClamp() throws {
        let (renderer, _) = makeRenderer()
        let base = makeSolidImage(width: 200, height: 100, color: .white)

        // Annotation extending 100px left, 60px top, 80px right, 40px bottom on 2x scale (= 50, 30, 40, 20 pt)
        let outsideRect = Annotation(
            kind: .rectangle(rect: CGRect(x: -100, y: -60, width: 380, height: 200)),
            style: AnnotationStyle(sizeLevel: 0)
        )
        let doc = ScreenshotDocument(baseImage: base, scaleFactor: 2.0, annotations: [outsideRect])
        let insets = renderer.computeExtendedCanvasInsets(for: doc)
        XCTAssertGreaterThanOrEqual(insets.left, 50)
        XCTAssertGreaterThanOrEqual(insets.top, 30)
        XCTAssertGreaterThanOrEqual(insets.right, 40)
        XCTAssertGreaterThanOrEqual(insets.bottom, 20)

        let rendered = try renderer.renderDocument(doc, includeBackdrop: false, downscaleTo1x: false)
        XCTAssertGreaterThanOrEqual(rendered.width, 380)
        XCTAssertGreaterThanOrEqual(rendered.height, 200)

        // Extreme coordinates clamp strictly to ExtendedCanvasInsets.maxExpansionPoints (6,000 pt)
        let extreme = Annotation(
            kind: .line(start: CGPoint(x: -50_000, y: -40_000), end: CGPoint(x: 60_000, y: 70_000))
        )
        let extremeDoc = ScreenshotDocument(baseImage: base, scaleFactor: 2.0, annotations: [extreme])
        let clamped = renderer.computeExtendedCanvasInsets(for: extremeDoc)
        XCTAssertEqual(clamped.left, 6_000)
        XCTAssertEqual(clamped.top, 6_000)
        XCTAssertEqual(clamped.right, 6_000)
        XCTAssertEqual(clamped.bottom, 6_000)
    }

    func testRenderDocumentDownscaleTo1xAndThumbnail() throws {
        let mock = CanvasMockImageProcessing()
        let (renderer, _) = makeRenderer(mock: mock)
        let base = makeSolidImage(width: 400, height: 200, color: .annotationBlue)
        let doc = ScreenshotDocument(baseImage: base, scaleFactor: 2.0)

        let downscaled = try renderer.renderDocument(doc, includeBackdrop: false, downscaleTo1x: true)
        XCTAssertEqual(mock.calls.downscaleCount, 1)
        XCTAssertEqual(downscaled.width, 200)
        XCTAssertEqual(downscaled.height, 100)

        let thumb = try XCTUnwrap(renderer.renderThumbnail(for: base, maxPixelDimension: 80))
        XCTAssertEqual(thumb.width, 80)
        XCTAssertEqual(thumb.height, 40)
    }

    // MARK: - 4. Unified Clean Opacity, Custom Border Width, Mosaic & Custom Font Size Regression Tests

    func testArrowUnifiedOpacityZeroOverlapSeamAndCustomStrokeWidth() throws {
        let (renderer, _) = makeRenderer()
        let base = makeSolidImage(width: 240, height: 140, color: .white)
        let pureRed = BSColor(r8: 240, g8: 20, b8: 20)

        for altStyle in [false, true] {
            let opaqueArrow = Annotation(
                kind: .arrow(start: CGPoint(x: 30, y: 70), end: CGPoint(x: 200, y: 70), controlPoint: nil),
                style: AnnotationStyle(
                    strokeColor: pureRed,
                    opacity: 1.0,
                    hasShadow: false,
                    arrowType: .line,
                    arrowAlternateStyle: altStyle,
                    customBorderWidth: 8.0
                )
            )
            let translucentArrow = Annotation(
                kind: .arrow(start: CGPoint(x: 30, y: 70), end: CGPoint(x: 200, y: 70), controlPoint: nil),
                style: AnnotationStyle(
                    strokeColor: pureRed,
                    opacity: 0.4,
                    hasShadow: false,
                    arrowType: .line,
                    arrowAlternateStyle: altStyle,
                    customBorderWidth: 8.0
                )
            )

            let imgOpaque = try renderer.renderAnnotations(on: base, annotations: [opaqueArrow], scaleFactor: 1.0)
            let imgTrans = try renderer.renderAnnotations(on: base, annotations: [translucentArrow], scaleFactor: 1.0)

            let shaftOpaque = rgbaAt(x: 90, y: 70, in: imgOpaque)
            let shaftTrans = rgbaAt(x: 90, y: 70, in: imgTrans)

            // Opaque shaft is saturated red; 0.4 opacity blends proportionally with white (~255*0.6 + 20*0.4 = 161)
            XCTAssertLessThan(Int(shaftOpaque.g), 30)
            XCTAssertGreaterThan(Int(shaftTrans.g), 140)
            XCTAssertLessThan(Int(shaftTrans.g), 185)

            // Verify ZERO dark overlap seam where shaft meets arrowhead: no pixel anywhere in the translucent arrow
            // may be darker (lower green channel) than the uniform translucent shaft!
            let ctx = CanvasGeometry.makeRGBAContext(width: imgTrans.width, height: imgTrans.height)!
            ctx.draw(imgTrans, in: CGRect(x: 0, y: 0, width: imgTrans.width, height: imgTrans.height))
            let ptr = ctx.data!.assumingMemoryBound(to: UInt8.self)
            var minGreenInArrow = 255
            for y in 0..<imgTrans.height {
                for x in 0..<imgTrans.width {
                    let o = y * ctx.bytesPerRow + x * 4
                    if ptr[o + 1] < 250 {
                        minGreenInArrow = min(minGreenInArrow, Int(ptr[o + 1]))
                    }
                }
            }
            XCTAssertGreaterThanOrEqual(
                minGreenInArrow,
                Int(shaftTrans.g) - 3,
                "Translucent arrow (altStyle=\(altStyle)) must have zero dark overlap seam where shaft meets head"
            )
        }

        // Tapered shape arrow at opacity 0.4 vs 1.0
        let shapeOpaque = Annotation(
            kind: .arrow(start: CGPoint(x: 30, y: 70), end: CGPoint(x: 200, y: 70), controlPoint: nil),
            style: AnnotationStyle(strokeColor: pureRed, opacity: 1.0, hasShadow: false, arrowType: .shape)
        )
        let shapeTrans = Annotation(
            kind: .arrow(start: CGPoint(x: 30, y: 70), end: CGPoint(x: 200, y: 70), controlPoint: nil),
            style: AnnotationStyle(strokeColor: pureRed, opacity: 0.4, hasShadow: false, arrowType: .shape)
        )
        let imgShapeOpaque = try renderer.renderAnnotations(on: base, annotations: [shapeOpaque], scaleFactor: 1.0)
        let imgShapeTrans = try renderer.renderAnnotations(on: base, annotations: [shapeTrans], scaleFactor: 1.0)
        XCTAssertLessThan(Int(rgbaAt(x: 150, y: 70, in: imgShapeOpaque).g), 30)
        XCTAssertGreaterThan(Int(rgbaAt(x: 150, y: 70, in: imgShapeTrans).g), 140)
    }

    func testRectangleAndOvalCustomBorderWidthAndUnifiedOpacity() throws {
        let (renderer, _) = makeRenderer()
        let base = makeSolidImage(width: 240, height: 180, color: .white)
        let blue = BSColor(r8: 10, g8: 90, b8: 240)
        let shapeRect = CGRect(x: 40, y: 30, width: 160, height: 120)

        func verticalBandThickness(atX x: Int, aroundY centerY: Int, in image: CGImage) -> Int {
            var count = 0
            for y in max(0, centerY - 15)...min(image.height - 1, centerY + 15) {
                let px = rgbaAt(x: x, y: y, in: image)
                if px.r < 245 || px.g < 245 || px.b < 245 {
                    count += 1
                }
            }
            return count
        }

        // Rectangle: customBorderWidth = 2 vs 14
        let rectThin = Annotation(
            kind: .rectangle(rect: shapeRect),
            style: AnnotationStyle(strokeColor: blue, opacity: 1.0, cornerRadius: 0, hasShadow: false, fillMode: .transparent, customBorderWidth: 2.0)
        )
        let rectThick = Annotation(
            kind: .rectangle(rect: shapeRect),
            style: AnnotationStyle(strokeColor: blue, opacity: 1.0, cornerRadius: 0, hasShadow: false, fillMode: .transparent, customBorderWidth: 14.0)
        )
        let rectTrans = Annotation(
            kind: .rectangle(rect: shapeRect),
            style: AnnotationStyle(strokeColor: blue, opacity: 0.4, cornerRadius: 0, hasShadow: false, fillMode: .translucent, customBorderWidth: 12.0)
        )

        let imgRectThin = try renderer.renderAnnotations(on: base, annotations: [rectThin], scaleFactor: 1.0)
        let imgRectThick = try renderer.renderAnnotations(on: base, annotations: [rectThick], scaleFactor: 1.0)
        let imgRectTrans = try renderer.renderAnnotations(on: base, annotations: [rectTrans], scaleFactor: 1.0)

        let thinBand = verticalBandThickness(atX: 120, aroundY: 30, in: imgRectThin)
        let thickBand = verticalBandThickness(atX: 120, aroundY: 30, in: imgRectThick)
        XCTAssertLessThanOrEqual(thinBand, 4)
        XCTAssertGreaterThanOrEqual(thickBand, 12)
        XCTAssertGreaterThan(thickBand, thinBand * 3)

        // Proportional opacity blending & zero double-seam between border and translucent fill
        let opaqueBorder = rgbaAt(x: 120, y: 30, in: imgRectThick)
        let transBorderOuter = rgbaAt(x: 120, y: 27, in: imgRectTrans)
        let transBorderInner = rgbaAt(x: 120, y: 33, in: imgRectTrans)
        let transInterior = rgbaAt(x: 120, y: 90, in: imgRectTrans)

        XCTAssertLessThan(Int(opaqueBorder.r), 20)
        XCTAssertGreaterThan(Int(transBorderOuter.r), 140)
        XCTAssertLessThan(Int(transBorderOuter.r), 175)
        XCTAssertEqual(Int(transBorderOuter.r), Int(transBorderInner.r), accuracy: 3, "Inner half of translucent rect border must not double-blend with fill")
        XCTAssertEqual(Int(transBorderOuter.g), Int(transBorderInner.g), accuracy: 3)
        XCTAssertGreaterThan(Int(transInterior.r), Int(transBorderOuter.r), "Translucent interior should be lighter than border")
        XCTAssertLessThan(Int(transInterior.r), 250, "Translucent interior should still be tinted")

        // Oval: customBorderWidth = 2 vs 14 and opacity = 0.4 vs 1.0
        let ovalThin = Annotation(
            kind: .oval(rect: shapeRect),
            style: AnnotationStyle(strokeColor: blue, opacity: 1.0, hasShadow: false, fillMode: .transparent, customBorderWidth: 2.0)
        )
        let ovalThick = Annotation(
            kind: .oval(rect: shapeRect),
            style: AnnotationStyle(strokeColor: blue, opacity: 1.0, hasShadow: false, fillMode: .transparent, customBorderWidth: 14.0)
        )
        let ovalTrans = Annotation(
            kind: .oval(rect: shapeRect),
            style: AnnotationStyle(strokeColor: blue, opacity: 0.4, hasShadow: false, fillMode: .translucent, customBorderWidth: 12.0)
        )

        let imgOvalThin = try renderer.renderAnnotations(on: base, annotations: [ovalThin], scaleFactor: 1.0)
        let imgOvalThick = try renderer.renderAnnotations(on: base, annotations: [ovalThick], scaleFactor: 1.0)
        let imgOvalTrans = try renderer.renderAnnotations(on: base, annotations: [ovalTrans], scaleFactor: 1.0)

        let ovalThinBand = verticalBandThickness(atX: 120, aroundY: 30, in: imgOvalThin)
        let ovalThickBand = verticalBandThickness(atX: 120, aroundY: 30, in: imgOvalThick)
        XCTAssertLessThanOrEqual(ovalThinBand, 4)
        XCTAssertGreaterThanOrEqual(ovalThickBand, 12)
        XCTAssertGreaterThan(ovalThickBand, ovalThinBand * 3)

        let ovalTransOuter = rgbaAt(x: 120, y: 27, in: imgOvalTrans)
        let ovalTransInner = rgbaAt(x: 120, y: 33, in: imgOvalTrans)
        XCTAssertGreaterThan(Int(ovalTransOuter.r), 140)
        XCTAssertLessThan(Int(ovalTransOuter.r), 175)
        XCTAssertEqual(Int(ovalTransOuter.r), Int(ovalTransInner.r), accuracy: 3, "Inner half of translucent oval border must not double-blend with fill")
    }

    func testMosaicRenderingDelegationGranularityRectOvalAndLivePreview() throws {
        // 1. Verify delegation to ImageProcessingServicing.applyMosaic with exact granularity & shape
        let mock = CanvasMockImageProcessing()
        let (mockRenderer, _) = makeRenderer(mock: mock)
        let whiteBase = makeSolidImage(width: 160, height: 120, color: .white)
        let targetRect = CGRect(x: 20, y: 20, width: 112, height: 84)

        let mockMosaic = Annotation(
            kind: .conceal(rect: targetRect, mode: .mosaic, shape: .oval, textBoxes: nil),
            style: AnnotationStyle(concealMode: .mosaic, concealShape: .oval, mosaicGranularity: 28)
        )
        _ = try mockRenderer.renderAnnotations(on: whiteBase, annotations: [mockMosaic], scaleFactor: 1.0)
        XCTAssertEqual(mock.calls.mosaicCount, 1)
        XCTAssertEqual(mock.calls.lastMosaicGranularity, 28)
        XCTAssertEqual(mock.calls.lastMosaicShape, .oval)

        // 2. End-to-end real CoreImageProcessingService mosaic rendering at granularity 6 vs 28 (rect & oval)
        let realRenderer = CanvasRenderer(
            imageProcessing: CoreImageProcessingService(),
            imageEncoding: CanvasTestImageEncoding()
        )
        // High-frequency patterned 160×120 base image (alternating colored stripes/tiles every 2px)
        let patternCtx = CanvasGeometry.makeRGBAContext(width: 160, height: 120)!
        patternCtx.translateBy(x: 0, y: 120)
        patternCtx.scaleBy(x: 1, y: -1)
        for y in stride(from: 0, to: 120, by: 2) {
            for x in stride(from: 0, to: 160, by: 2) {
                let r = UInt8((x * 3 + y) % 256)
                let g = UInt8(((x / 2 + y / 2).isMultiple(of: 2)) ? 240 : 20)
                let b = UInt8((255 - (y * 2)) % 256)
                patternCtx.setFillColor(BSColor(r8: r, g8: g, b8: b).cgColor)
                patternCtx.fill(CGRect(x: x, y: y, width: 2, height: 2))
            }
        }
        let patternBase = patternCtx.makeImage()!

        let fineRect = Annotation(
            kind: .conceal(rect: targetRect, mode: .mosaic, shape: .rectangle, textBoxes: nil),
            style: AnnotationStyle(concealMode: .mosaic, concealShape: .rectangle, mosaicGranularity: 6)
        )
        let coarseRect = Annotation(
            kind: .conceal(rect: targetRect, mode: .mosaic, shape: .rectangle, textBoxes: nil),
            style: AnnotationStyle(concealMode: .mosaic, concealShape: .rectangle, mosaicGranularity: 28)
        )
        let ovalMosaic = Annotation(
            kind: .conceal(rect: targetRect, mode: .mosaic, shape: .oval, textBoxes: nil),
            style: AnnotationStyle(concealMode: .mosaic, concealShape: .oval, mosaicGranularity: 16)
        )

        let outFine = try realRenderer.renderAnnotations(on: patternBase, annotations: [fineRect], scaleFactor: 1.0)
        let outCoarse = try realRenderer.renderAnnotations(on: patternBase, annotations: [coarseRect], scaleFactor: 1.0)
        let outOval = try realRenderer.renderAnnotations(on: patternBase, annotations: [ovalMosaic], scaleFactor: 1.0)

        // Inside coarse (28px) first tile (20..<48, 20..<48), all pixels must share identical averaged color
        let tileTL = rgbaAt(x: 21, y: 21, in: outCoarse)
        let tileBR = rgbaAt(x: 46, y: 46, in: outCoarse)
        XCTAssertEqual(tileTL.r, tileBR.r)
        XCTAssertEqual(tileTL.g, tileBR.g)
        XCTAssertEqual(tileTL.b, tileBR.b)

        // Count spatial color transitions inside targetRect: fine (6px) must have strictly more transitions than coarse (28px)
        func horizontalTransitions(in image: CGImage, rect: CGRect) -> Int {
            let ctx = CanvasGeometry.makeRGBAContext(width: image.width, height: image.height)!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            let ptr = ctx.data!.assumingMemoryBound(to: UInt8.self)
            var transitions = 0
            for y in Int(rect.minY)..<Int(rect.maxY) {
                for x in (Int(rect.minX) + 1)..<Int(rect.maxX) {
                    let cur = y * ctx.bytesPerRow + x * 4
                    let prev = cur - 4
                    if ptr[cur] != ptr[prev] || ptr[cur + 1] != ptr[prev + 1] || ptr[cur + 2] != ptr[prev + 2] {
                        transitions += 1
                    }
                }
            }
            return transitions
        }

        let fineTransitions = horizontalTransitions(in: outFine, rect: targetRect)
        let coarseTransitions = horizontalTransitions(in: outCoarse, rect: targetRect)
        XCTAssertGreaterThan(fineTransitions, coarseTransitions * 3)

        // Pixels outside rect remain untouched
        XCTAssertEqual(rgbaAt(x: 5, y: 5, in: outCoarse).r, rgbaAt(x: 5, y: 5, in: patternBase).r)
        XCTAssertEqual(rgbaAt(x: 5, y: 5, in: outCoarse).g, rgbaAt(x: 5, y: 5, in: patternBase).g)

        // Oval mosaic leaves corner pixel (21, 21) outside the inscribed oval untouched while mosaicking center
        let baseCorner = rgbaAt(x: 21, y: 21, in: patternBase)
        let ovalCorner = rgbaAt(x: 21, y: 21, in: outOval)
        XCTAssertEqual(ovalCorner.r, baseCorner.r)
        XCTAssertEqual(ovalCorner.g, baseCorner.g)
        XCTAssertEqual(ovalCorner.b, baseCorner.b)
        XCTAssertGreaterThan(countDifferentPixels(patternBase, outOval), 1000)

        // 3. Live drag preview (`drawSingleAnnotation` with source image vs fallback without source image)
        let previewWithSrcCtx = CanvasGeometry.makeRGBAContext(width: 160, height: 120)!
        previewWithSrcCtx.translateBy(x: 0, y: 120)
        previewWithSrcCtx.scaleBy(x: 1, y: -1)
        realRenderer.annotationRenderer.drawSingleAnnotation(
            coarseRect,
            in: previewWithSrcCtx,
            scaleFactor: 1.0,
            originOffset: .zero,
            sourceImageForMagnifier: patternBase
        )
        let previewWithSrc = previewWithSrcCtx.makeImage()!
        let pTL = rgbaAt(x: 24, y: 24, in: previewWithSrc)
        let pBR = rgbaAt(x: 42, y: 42, in: previewWithSrc)
        XCTAssertEqual(pTL.r, tileTL.r, accuracy: 2)
        XCTAssertEqual(pTL.r, pBR.r, accuracy: 1, "Live mosaic drag preview must render uniform granularity tiles")

        let previewFallbackCtx = CanvasGeometry.makeRGBAContext(width: 160, height: 120)!
        previewFallbackCtx.translateBy(x: 0, y: 120)
        previewFallbackCtx.scaleBy(x: 1, y: -1)
        realRenderer.annotationRenderer.drawSingleAnnotation(
            coarseRect,
            in: previewFallbackCtx,
            scaleFactor: 1.0,
            originOffset: .zero,
            sourceImageForMagnifier: nil
        )
        let previewFallback = previewFallbackCtx.makeImage()!
        XCTAssertGreaterThan(rgbaAt(x: 25, y: 25, in: previewFallback).a, 50, "Fallback pixel-grid indicator must draw visibly when source image is nil")
    }

    func testTextAnnotationCustomFontSizeColorAndUnifiedOpacity() throws {
        let (renderer, _) = makeRenderer()
        let base = makeSolidImage(width: 360, height: 160, color: .white)
        let customGreen = BSColor(r8: 20, g8: 160, b8: 55)

        let smallText = Annotation(
            kind: .text(origin: CGPoint(x: 20, y: 20), boxSize: nil, content: "Jiest"),
            style: AnnotationStyle(
                strokeColor: customGreen,
                opacity: 1.0,
                hasShadow: false,
                fillMode: .transparent,
                customFontSize: 14.0
            )
        )
        let largeText = Annotation(
            kind: .text(origin: CGPoint(x: 20, y: 20), boxSize: nil, content: "Jiest"),
            style: AnnotationStyle(
                strokeColor: customGreen,
                opacity: 1.0,
                hasShadow: false,
                fillMode: .transparent,
                customFontSize: 48.0
            )
        )
        let largeTranslucentText = Annotation(
            kind: .text(origin: CGPoint(x: 20, y: 20), boxSize: nil, content: "Jiest"),
            style: AnnotationStyle(
                strokeColor: customGreen,
                opacity: 0.35,
                hasShadow: false,
                fillMode: .transparent,
                customFontSize: 48.0
            )
        )
        let pillOpaque = Annotation(
            kind: .text(origin: CGPoint(x: 20, y: 20), boxSize: CGSize(width: 220, height: 80), content: "A"),
            style: AnnotationStyle(
                strokeColor: customGreen,
                opacity: 1.0,
                hasShadow: false,
                fillMode: .opaque,
                customFontSize: 36.0
            )
        )
        let pillTranslucent = Annotation(
            kind: .text(origin: CGPoint(x: 20, y: 20), boxSize: CGSize(width: 220, height: 80), content: "A"),
            style: AnnotationStyle(
                strokeColor: customGreen,
                opacity: 0.35,
                hasShadow: false,
                fillMode: .opaque,
                customFontSize: 36.0
            )
        )

        let imgSmall = try renderer.renderAnnotations(on: base, annotations: [smallText], scaleFactor: 1.0)
        let imgLarge = try renderer.renderAnnotations(on: base, annotations: [largeText], scaleFactor: 1.0)
        let imgLargeTrans = try renderer.renderAnnotations(on: base, annotations: [largeTranslucentText], scaleFactor: 1.0)
        let imgPillOpaque = try renderer.renderAnnotations(on: base, annotations: [pillOpaque], scaleFactor: 1.0)
        let imgPillTrans = try renderer.renderAnnotations(on: base, annotations: [pillTranslucent], scaleFactor: 1.0)

        let smallPixels = countDifferentPixels(base, imgSmall)
        let largePixels = countDifferentPixels(base, imgLarge)
        XCTAssertGreaterThan(smallPixels, 40)
        XCTAssertGreaterThan(largePixels, smallPixels * 4, "48pt text must cover substantially more pixels than 14pt text")

        // Verify custom green color and opacity = 0.35 vs 1.0 on rendered glyphs
        func darkestGlyphPixel(in image: CGImage) -> (r: UInt8, g: UInt8, b: UInt8) {
            let ctx = CanvasGeometry.makeRGBAContext(width: image.width, height: image.height)!
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            let ptr = ctx.data!.assumingMemoryBound(to: UInt8.self)
            var best = (r: UInt8(255), g: UInt8(255), b: UInt8(255))
            var bestScore = Int.max
            for y in 0..<image.height {
                for x in 0..<image.width {
                    let o = y * ctx.bytesPerRow + x * 4
                    let score = Int(ptr[o]) + Int(ptr[o + 1]) + Int(ptr[o + 2])
                    if score < bestScore {
                        bestScore = score
                        best = (ptr[o], ptr[o + 1], ptr[o + 2])
                    }
                }
            }
            return best
        }

        let opaqueGlyph = darkestGlyphPixel(in: imgLarge)
        let transGlyph = darkestGlyphPixel(in: imgLargeTrans)
        XCTAssertGreaterThan(Int(opaqueGlyph.g), Int(opaqueGlyph.r) + 80, "Text glyphs should render in custom green color")
        XCTAssertLessThan(Int(opaqueGlyph.r), 45)
        XCTAssertGreaterThan(Int(transGlyph.r), 145, "0.35 opacity text glyphs must blend proportionally with white base")
        XCTAssertLessThan(Int(transGlyph.r), 205)

        // Pill background fades cleanly at 0.35 opacity (~255*0.65 + 20*0.35 = 173)
        let bgOpaque = rgbaAt(x: 200, y: 60, in: imgPillOpaque)
        let bgTrans = rgbaAt(x: 200, y: 60, in: imgPillTrans)
        XCTAssertLessThan(Int(bgOpaque.r), 35)
        XCTAssertGreaterThan(Int(bgTrans.r), 155)
        XCTAssertLessThan(Int(bgTrans.r), 195)
    }
}
