import CoreGraphics
import Foundation
@testable import Jiest

internal enum CaptureTestFixtures {
    /// Creates a solid-color sRGB RGBA8 `CGImage`.
    static func makeSolidImage(width: Int, height: Int, color: BSColor) -> CGImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        )!
        ctx.setBlendMode(.copy)
        ctx.setFillColor(color.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    /// Creates a rich, non-repeating vertical document image where every row has a distinct color/pattern
    /// signature so vertical scroll alignment can be verified down to single-pixel accuracy.
    static func makeRichScrollingDocument(width: Int = 240, totalHeight: Int = 520) -> CGImage {
        let bytesPerRow = width * 4
        var bytes = [UInt8](repeating: 255, count: bytesPerRow * totalHeight)

        for y in 0..<totalHeight {
            let band = y / 18
            let rowInBand = y % 18
            let baseR = UInt8((band * 37 + 40) % 210)
            let baseG = UInt8((band * 73 + 60) % 210)
            let baseB = UInt8((band * 113 + 80) % 210)

            for x in 0..<width {
                let idx = y * bytesPerRow + x * 4
                // Horizontal bar motif + unique per-row gradient modulation + diagonal marker
                let isSeparator = (rowInBand == 0)
                let isTextBlock = (rowInBand >= 5 && rowInBand <= 12) && (x >= 16 && x < 16 + ((band * 29 + 55) % max(20, width - 60)))
                let isDiagMarker = abs(x - ((y * 3) % max(1, width - 30))) < 5

                if isSeparator {
                    bytes[idx] = 210
                    bytes[idx + 1] = 214
                    bytes[idx + 2] = 220
                } else if isDiagMarker {
                    bytes[idx] = UInt8((y * 5 + 30) % 255)
                    bytes[idx + 1] = UInt8((255 - (y * 3) % 255))
                    bytes[idx + 2] = UInt8((y * 11 + 90) % 255)
                } else if isTextBlock {
                    bytes[idx] = baseR
                    bytes[idx + 1] = baseG
                    bytes[idx + 2] = baseB
                } else {
                    // Subtle non-periodic row tint so even margins carry unique identity
                    let mod = UInt8((y * 7 + x / 16) % 24)
                    bytes[idx] = 248 &- mod / 2
                    bytes[idx + 1] = 246 &- (mod % 11)
                    bytes[idx + 2] = 250 &- (mod / 3)
                }
                bytes[idx + 3] = 255
            }
        }

        let buffer = CapturePixelBuffer(
            width: width,
            height: totalHeight,
            bytesPerRow: bytesPerRow,
            bytes: bytes
        )
        return buffer.makeCGImage()!
    }

    /// Slices a viewport frame from a tall document, optionally overlaying a fixed sticky header
    /// and/or fixed sticky footer (and optional moving scrollbar thumb on the far right).
    static func sliceScrollingViewport(
        from document: CGImage,
        scrollOffsetY: Int,
        viewportHeight: Int,
        stickyHeaderHeight: Int = 0,
        stickyFooterHeight: Int = 0,
        drawMovingScrollbar: Bool = false
    ) -> CGImage {
        let width = document.width
        let bodyHeight = viewportHeight - stickyHeaderHeight - stickyFooterHeight
        precondition(bodyHeight > 0)
        precondition(scrollOffsetY >= 0 && scrollOffsetY + bodyHeight <= document.height)

        let docBuffer = CapturePixelBuffer(cgImage: document)!
        let bpr = width * 4
        var out = [UInt8](repeating: 255, count: bpr * viewportHeight)

        // 1. Copy scrollable body rows into [stickyHeaderHeight ..< viewportHeight - stickyFooterHeight]
        for row in 0..<bodyHeight {
            let srcY = scrollOffsetY + row
            let dstY = stickyHeaderHeight + row
            let srcStart = srcY * docBuffer.bytesPerRow
            let dstStart = dstY * bpr
            out.replaceSubrange(dstStart..<(dstStart + bpr), with: docBuffer.bytes[srcStart..<(srcStart + bpr)])
        }

        // 2. Render fixed sticky header (distinct dark slate nav bar with white logo dots)
        for y in 0..<stickyHeaderHeight {
            for x in 0..<width {
                let idx = y * bpr + x * 4
                let isAccent = (x >= 12 && x <= 44 && y >= 8 && y <= max(8, stickyHeaderHeight - 9))
                let isBottomBorder = (y == stickyHeaderHeight - 1)
                if isBottomBorder {
                    out[idx] = 18; out[idx + 1] = 24; out[idx + 2] = 36; out[idx + 3] = 255
                } else if isAccent {
                    out[idx] = 56; out[idx + 1] = 142; out[idx + 2] = 245; out[idx + 3] = 255
                } else {
                    out[idx] = 30; out[idx + 1] = 36; out[idx + 2] = 48; out[idx + 3] = 255
                }
            }
        }

        // 3. Render fixed sticky footer (distinct warm status bar)
        let footerStart = viewportHeight - stickyFooterHeight
        for y in footerStart..<viewportHeight {
            for x in 0..<width {
                let idx = y * bpr + x * 4
                let isTopBorder = (y == footerStart)
                let isPill = (x >= width - 64 && x <= width - 16 && y >= footerStart + 6 && y <= viewportHeight - 7)
                if isTopBorder {
                    out[idx] = 160; out[idx + 1] = 164; out[idx + 2] = 172; out[idx + 3] = 255
                } else if isPill {
                    out[idx] = 48; out[idx + 1] = 190; out[idx + 2] = 104; out[idx + 3] = 255
                } else {
                    out[idx] = 232; out[idx + 1] = 234; out[idx + 2] = 238; out[idx + 3] = 255
                }
            }
        }

        // 4. Optional moving scrollbar thumb along the far right 8px
        if drawMovingScrollbar && width > 160 {
            let maxScroll = max(1, document.height - bodyHeight)
            let thumbH = max(14, bodyHeight / 4)
            let thumbTop = stickyHeaderHeight + Int(Double(scrollOffsetY) / Double(maxScroll) * Double(bodyHeight - thumbH))
            for y in thumbTop..<min(viewportHeight - stickyFooterHeight, thumbTop + thumbH) {
                for x in (width - 8)..<(width - 2) {
                    let idx = y * bpr + x * 4
                    out[idx] = 110; out[idx + 1] = 112; out[idx + 2] = 118; out[idx + 3] = 255
                }
            }
        }

        let buf = CapturePixelBuffer(width: width, height: viewportHeight, bytesPerRow: bpr, bytes: out)
        return buf.makeCGImage()!
    }

    /// Creates a synthetic rounded-rect window image centered inside a transparent canvas with a
    /// soft semi-transparent drop shadow fringe around the window body.
    static func makeWindowWithShadowImage(
        bodyWidth: Int = 200,
        bodyHeight: Int = 140,
        shadowMargin: Int = 30,
        cornerRadius: Int = 12,
        bodyColor: BSColor = BSColor(r8: 245, g8: 247, b8: 250)
    ) -> CGImage {
        let totalW = bodyWidth + shadowMargin * 2
        let totalH = bodyHeight + shadowMargin * 2
        let bpr = totalW * 4
        var bytes = [UInt8](repeating: 0, count: bpr * totalH)

        let bodyRect = CGRect(x: shadowMargin, y: shadowMargin, width: bodyWidth, height: bodyHeight)
        let r = CGFloat(cornerRadius)

        for y in 0..<totalH {
            for x in 0..<totalW {
                let pt = CGPoint(x: CGFloat(x) + 0.5, y: CGFloat(y) + 0.5)
                let dist = signedDistanceToRoundedRect(point: pt, rect: bodyRect, radius: r)
                let idx = y * bpr + x * 4

                if dist <= 0 {
                    // Inside opaque rounded window body
                    bytes[idx] = bodyColor.r8
                    bytes[idx + 1] = bodyColor.g8
                    bytes[idx + 2] = bodyColor.b8
                    bytes[idx + 3] = 255
                } else if dist < CGFloat(shadowMargin) * 0.75 {
                    // Semi-transparent outer drop shadow (alpha <= 105, well below trim threshold 200)
                    let t = 1.0 - (dist / (CGFloat(shadowMargin) * 0.75))
                    let alpha = UInt8((t * t * 105.0).rounded())
                    bytes[idx] = 0
                    bytes[idx + 1] = 0
                    bytes[idx + 2] = 0
                    bytes[idx + 3] = alpha
                } else {
                    // Fully transparent outer corner
                    bytes[idx] = 0
                    bytes[idx + 1] = 0
                    bytes[idx + 2] = 0
                    bytes[idx + 3] = 0
                }
            }
        }

        return CapturePixelBuffer(width: totalW, height: totalH, bytesPerRow: bpr, bytes: bytes).makeCGImage()!
    }

    /// Creates a UI layout image with solid background and crisp colored rectangles for edge-detection tests.
    static func makeUIElementImage(
        width: Int,
        height: Int,
        background: BSColor,
        boxes: [(rect: CGRect, color: BSColor)]
    ) -> CGImage {
        let bpr = width * 4
        var bytes = [UInt8](repeating: 0, count: bpr * height)
        for y in 0..<height {
            for x in 0..<width {
                let idx = y * bpr + x * 4
                bytes[idx] = background.r8
                bytes[idx + 1] = background.g8
                bytes[idx + 2] = background.b8
                bytes[idx + 3] = 255
            }
        }

        for (rect, color) in boxes {
            let minX = max(0, Int(rect.minX.rounded()))
            let maxX = min(width, Int(rect.maxX.rounded()))
            let minY = max(0, Int(rect.minY.rounded()))
            let maxY = min(height, Int(rect.maxY.rounded()))
            guard maxX > minX, maxY > minY else { continue }
            for y in minY..<maxY {
                for x in minX..<maxX {
                    let idx = y * bpr + x * 4
                    bytes[idx] = color.r8
                    bytes[idx + 1] = color.g8
                    bytes[idx + 2] = color.b8
                    bytes[idx + 3] = 255
                }
            }
        }

        return CapturePixelBuffer(width: width, height: height, bytesPerRow: bpr, bytes: bytes).makeCGImage()!
    }

    private static func signedDistanceToRoundedRect(point: CGPoint, rect: CGRect, radius: CGFloat) -> CGFloat {
        let halfW = rect.width / 2
        let halfH = rect.height / 2
        let cx = rect.midX
        let cy = rect.midY
        let clampedR = min(radius, min(halfW, halfH))

        let qx = abs(point.x - cx) - (halfW - clampedR)
        let qy = abs(point.y - cy) - (halfH - clampedR)
        let outside = hypot(max(qx, 0), max(qy, 0))
        let inside = min(max(qx, qy), 0)
        return outside + inside - clampedR
    }
}

/// Deterministic `@MainActor` mock implementation of `ScreenCaptureBackend` for fast headless unit tests.
@MainActor
internal final class MockScreenCaptureBackend: ScreenCaptureBackend {
    var permissions = PermissionStatus(screenRecordingGranted: true, accessibilityGranted: true)
    var primaryHeight: CGFloat = 900
    var mouseLocationQuartz: CGPoint = CGPoint(x: 200, y: 200)
    var frontmostPID: pid_t? = 4200

    var displays: [DisplayInfo] = []
    var windows: [WindowInfo] = []
    var displayImages: [CGDirectDisplayID: CGImage] = [:]
    var windowImages: [CGWindowID: CGImage] = [:]
    var wallpaperImages: [CGDirectDisplayID: CGImage] = [:]
    private(set) var displayQueryCount = 0
    private(set) var windowQueryCount = 0
    private(set) var allDisplaysCaptureCount = 0

    /// Optional scripted sequence of images returned by `captureScreenRect` (used to drive scrolling capture tests).
    var scriptedRectCaptures: [(image: CGImage, scaleFactor: CGFloat, displayID: CGDirectDisplayID?)] = [] {
        didSet { scriptedIndex = 0 }
    }
    private var scriptedIndex: Int = 0

    /// Recorded scroll wheel calls `(point, deltaPixelsY)`.
    var recordedScrollEvents: [(point: CGPoint, deltaPixelsY: Int32)] = []
    /// Recorded captured display IDs & `includeCursor` flags.
    var recordedDisplayCaptures: [(displayID: CGDirectDisplayID, includeCursor: Bool)] = []
    /// Recorded captured window IDs & styles.
    var recordedWindowCaptures: [(windowID: CGWindowID, style: WindowBackgroundStyle)] = []
    /// Recorded raw multi-window captures.
    var recordedRawWindowCaptures: [(windowID: CGWindowID, trimShadow: Bool)] = []
    /// Recorded wallpaper region captures.
    var recordedWallpaperRegionCaptures: [CGRect] = []

    func checkPermissions() -> PermissionStatus {
        permissions
    }

    func requestScreenRecordingPermission() -> Bool {
        permissions.screenRecordingGranted
    }

    func requestAccessibilityPermission(prompt: Bool) -> Bool {
        _ = prompt
        return permissions.accessibilityGranted
    }

    func primaryDisplayHeight() -> CGFloat {
        primaryHeight
    }

    func currentMouseLocationQuartz() -> CGPoint {
        mouseLocationQuartz
    }

    func frontmostApplicationPID() -> pid_t? {
        frontmostPID
    }

    func availableDisplays() async throws -> [DisplayInfo] {
        displayQueryCount += 1
        return displays
    }

    func availableWindows(excludingSelf: Bool) async throws -> [WindowInfo] {
        windowQueryCount += 1
        return windows
    }

    func captureDisplay(
        displayID: CGDirectDisplayID,
        includeCursor: Bool,
        excludeSelfWindows: Bool,
        additionalExcludedWindowIDs: Set<CGWindowID>
    ) async throws -> (image: CGImage, display: DisplayInfo) {
        _ = (excludeSelfWindows, additionalExcludedWindowIDs)
        guard permissions.screenRecordingGranted else {
            throw JiestError.screenRecordingPermissionDenied
        }
        guard let display = displays.first(where: { $0.displayID == displayID }),
              let image = displayImages[displayID] else {
            throw JiestError.noDisplayAvailable
        }
        recordedDisplayCaptures.append((displayID, includeCursor))
        return (image, display)
    }

    func captureAllDisplays(
        includeCursor: Bool,
        excludeSelfWindows: Bool,
        additionalExcludedWindowIDs: Set<CGWindowID>
    ) async throws -> [(display: DisplayInfo, image: CGImage)] {
        allDisplaysCaptureCount += 1
        _ = (includeCursor, excludeSelfWindows, additionalExcludedWindowIDs)
        guard permissions.screenRecordingGranted else {
            throw JiestError.screenRecordingPermissionDenied
        }
        return displays.compactMap { disp in
            guard let img = displayImages[disp.displayID] else { return nil }
            return (disp, img)
        }
    }

    func captureScreenRect(
        _ quartzRect: CGRect,
        includeCursor: Bool,
        excludeSelfWindows: Bool,
        additionalExcludedWindowIDs: Set<CGWindowID>
    ) async throws -> (image: CGImage, scaleFactor: CGFloat, displayID: CGDirectDisplayID?) {
        _ = (includeCursor, excludeSelfWindows, additionalExcludedWindowIDs)
        guard permissions.screenRecordingGranted else {
            throw JiestError.screenRecordingPermissionDenied
        }

        if !scriptedRectCaptures.isEmpty {
            let idx = min(scriptedIndex, scriptedRectCaptures.count - 1)
            scriptedIndex += 1
            return scriptedRectCaptures[idx]
        }

        let snapshots = displays.compactMap { disp -> (DisplayInfo, CGImage)? in
            guard let img = displayImages[disp.displayID] else { return nil }
            return (disp, img)
        }
        guard let composited = CaptureCoordinateConverter.cropAndComposite(
            quartzRect: quartzRect,
            from: snapshots
        ) else {
            throw JiestError.invalidCaptureRect
        }
        return (composited.image, composited.scaleFactor, composited.primaryDisplay.displayID)
    }

    func captureWindow(
        windowID: CGWindowID,
        style: WindowBackgroundStyle,
        includeCursor: Bool
    ) async throws -> (image: CGImage, windowInfo: WindowInfo, scaleFactor: CGFloat, displayID: CGDirectDisplayID?) {
        _ = includeCursor
        guard permissions.screenRecordingGranted else {
            throw JiestError.screenRecordingPermissionDenied
        }
        guard let info = windows.first(where: { $0.windowID == windowID }),
              let rawImg = windowImages[windowID] else {
            throw JiestError.noWindowAvailable
        }
        recordedWindowCaptures.append((windowID, style))
        let display = CaptureCoordinateConverter.displayIntersectingMost(quartzRect: info.frame, displays: displays)
        let scale = display?.backingScaleFactor ?? 2.0
        let wp = display.flatMap { wallpaperImages[$0.displayID] }
        let extraPad: CGFloat = {
            switch style {
            case .wallpaper, .solidColor: return 12
            case .transparent, .trimShadow: return 0
            }
        }()
        guard let composited = WindowBackgroundCompositor.composite(
            windowImage: rawImg,
            style: style,
            scaleFactor: scale,
            wallpaperImage: wp,
            extraPaddingPoints: extraPad
        ) else {
            throw JiestError.captureFailed("Composite failed in mock.")
        }
        return (composited, info, scale, display?.displayID)
    }

    func captureRawWindow(
        windowID: CGWindowID,
        trimShadow: Bool,
        includeCursor: Bool
    ) async throws -> (image: CGImage, windowInfo: WindowInfo, scaleFactor: CGFloat, displayID: CGDirectDisplayID?) {
        _ = includeCursor
        guard permissions.screenRecordingGranted else {
            throw JiestError.screenRecordingPermissionDenied
        }
        guard let info = windows.first(where: { $0.windowID == windowID }),
              let rawImg = windowImages[windowID] else {
            throw JiestError.noWindowAvailable
        }
        recordedRawWindowCaptures.append((windowID, trimShadow))
        let display = CaptureCoordinateConverter.displayIntersectingMost(quartzRect: info.frame, displays: displays)
        let scale = display?.backingScaleFactor ?? 2.0
        let resultImg = trimShadow ? (WindowBackgroundCompositor.trimDropShadow(from: rawImg) ?? rawImg) : rawImg
        return (resultImg, info, scale, display?.displayID)
    }

    func captureWallpaperRegion(
        quartzRect: CGRect,
        scaleFactor: CGFloat
    ) async -> CGImage? {
        _ = scaleFactor
        guard permissions.screenRecordingGranted else { return nil }
        recordedWallpaperRegionCaptures.append(quartzRect)
        if let display = CaptureCoordinateConverter.displayIntersectingMost(quartzRect: quartzRect, displays: displays) {
            return wallpaperImages[display.displayID]
        }
        return wallpaperImages.values.first
    }

    @discardableResult
    func postScrollWheelEvent(at quartzPoint: CGPoint, deltaPixelsY: Int32) -> Bool {
        recordedScrollEvents.append((quartzPoint, deltaPixelsY))
        return permissions.accessibilityGranted
    }

    func postScrollWheelEvent(at quartzPoint: CGPoint, deltaPixelsX: Int32, deltaPixelsY: Int32) -> Bool {
        recordedScrollEvents.append((quartzPoint, deltaPixelsY == 0 ? deltaPixelsX : deltaPixelsY))
        return permissions.accessibilityGranted
    }
}
