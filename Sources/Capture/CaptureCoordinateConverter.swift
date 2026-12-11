import AppKit
import CoreGraphics
import Foundation

/// Converts coordinates accurately between AppKit global screen space (bottom-left origin, points),
/// Quartz/CoreGraphics global display space (top-left origin, points), and display physical pixel space
/// across multi-monitor mixed-DPI setups.
internal enum CaptureCoordinateConverter {
    /// Returns the height (in points) of the primary display (`CGMainDisplayID()`), which defines
    /// the Y-flip anchor between AppKit global coordinates and Quartz global coordinates.
    @MainActor
    static func currentPrimaryDisplayHeight() -> CGFloat {
        let mainID = CGMainDisplayID()
        let bounds = CGDisplayBounds(mainID)
        if bounds.height > 0 {
            return bounds.height
        }
        if let zeroScreen = NSScreen.screens.first(where: { $0.frame.origin == .zero }) {
            return zeroScreen.frame.height
        }
        return NSScreen.screens.first?.frame.height ?? 900
    }

    /// Converts a point from AppKit global coordinates (bottom-left origin) to Quartz global coordinates (top-left origin).
    static func appKitToQuartz(point: CGPoint, primaryDisplayHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryDisplayHeight - point.y)
    }

    /// Converts a point from Quartz global coordinates (top-left origin) to AppKit global coordinates (bottom-left origin).
    static func quartzToAppKit(point: CGPoint, primaryDisplayHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryDisplayHeight - point.y)
    }

    /// Converts a rectangle from AppKit global coordinates (bottom-left origin) to Quartz global coordinates (top-left origin).
    static func appKitToQuartz(rect: CGRect, primaryDisplayHeight: CGFloat) -> CGRect {
        let standardized = rect.standardized
        return CGRect(
            x: standardized.origin.x,
            y: primaryDisplayHeight - standardized.maxY,
            width: standardized.width,
            height: standardized.height
        )
    }

    /// Converts a rectangle from Quartz global coordinates (top-left origin) to AppKit global coordinates (bottom-left origin).
    static func quartzToAppKit(rect: CGRect, primaryDisplayHeight: CGFloat) -> CGRect {
        let standardized = rect.standardized
        return CGRect(
            x: standardized.origin.x,
            y: primaryDisplayHeight - standardized.maxY,
            width: standardized.width,
            height: standardized.height
        )
    }

    /// Converts a Quartz global point into physical pixel coordinates (top-left origin) inside a display image.
    /// Returns `nil` if the point lies outside `displayFrame`.
    static func quartzPointToPixelPoint(
        _ quartzPoint: CGPoint,
        inDisplayFrame displayFrame: CGRect,
        imagePixelSize: CGSize
    ) -> CGPoint? {
        guard displayFrame.width > 0, displayFrame.height > 0,
              imagePixelSize.width > 0, imagePixelSize.height > 0 else {
            return nil
        }
        let relX = quartzPoint.x - displayFrame.origin.x
        let relY = quartzPoint.y - displayFrame.origin.y
        guard relX >= 0, relY >= 0, relX <= displayFrame.width, relY <= displayFrame.height else {
            return nil
        }
        let scaleX = imagePixelSize.width / displayFrame.width
        let scaleY = imagePixelSize.height / displayFrame.height
        let px = min(max(0, (relX * scaleX).rounded(.down)), imagePixelSize.width - 1)
        let py = min(max(0, (relY * scaleY).rounded(.down)), imagePixelSize.height - 1)
        return CGPoint(x: px, y: py)
    }

    /// Converts a Quartz global rectangle into a clamped integer pixel rectangle inside a display image.
    /// Returns `nil` if the rectangle does not intersect `displayFrame` with positive area.
    static func quartzRectToPixelRect(
        _ quartzRect: CGRect,
        inDisplayFrame displayFrame: CGRect,
        imagePixelSize: CGSize
    ) -> CGRect? {
        guard displayFrame.width > 0, displayFrame.height > 0,
              imagePixelSize.width > 0, imagePixelSize.height > 0 else {
            return nil
        }
        let clipped = quartzRect.standardized.intersection(displayFrame)
        guard !clipped.isNull, clipped.width > 0, clipped.height > 0 else {
            return nil
        }

        let scaleX = imagePixelSize.width / displayFrame.width
        let scaleY = imagePixelSize.height / displayFrame.height

        let minX = max(0, ((clipped.minX - displayFrame.minX) * scaleX).rounded(.down))
        let minY = max(0, ((clipped.minY - displayFrame.minY) * scaleY).rounded(.down))
        let maxX = min(imagePixelSize.width, ((clipped.maxX - displayFrame.minX) * scaleX).rounded(.up))
        let maxY = min(imagePixelSize.height, ((clipped.maxY - displayFrame.minY) * scaleY).rounded(.up))

        let width = maxX - minX
        let height = maxY - minY
        guard width >= 1, height >= 1 else {
            return nil
        }
        return CGRect(x: minX, y: minY, width: width, height: height)
    }

    /// Returns the display containing the given Quartz global point, or the nearest display if slightly outside.
    static func displayContaining(quartzPoint: CGPoint, displays: [DisplayInfo]) -> DisplayInfo? {
        if let exact = displays.first(where: { $0.frame.contains(quartzPoint) }) {
            return exact
        }
        // Fallback: nearest display by clamped distance
        return displays.min { lhs, rhs in
            squaredDistance(from: quartzPoint, to: lhs.frame) < squaredDistance(from: quartzPoint, to: rhs.frame)
        }
    }

    /// Returns the display containing the given AppKit global point (such as `NSEvent.mouseLocation`).
    static func displayContaining(
        appKitPoint: CGPoint,
        displays: [DisplayInfo],
        primaryDisplayHeight: CGFloat
    ) -> DisplayInfo? {
        let quartzPoint = appKitToQuartz(point: appKitPoint, primaryDisplayHeight: primaryDisplayHeight)
        return displayContaining(quartzPoint: quartzPoint, displays: displays)
    }

    /// Returns the display that has the largest intersection area with `quartzRect`.
    static func displayIntersectingMost(quartzRect: CGRect, displays: [DisplayInfo]) -> DisplayInfo? {
        let standardized = quartzRect.standardized
        var bestDisplay: DisplayInfo?
        var bestArea: CGFloat = 0

        for display in displays {
            let intersection = standardized.intersection(display.frame)
            if !intersection.isNull {
                let area = intersection.width * intersection.height
                if area > bestArea {
                    bestArea = area
                    bestDisplay = display
                }
            }
        }
        if let bestDisplay {
            return bestDisplay
        }
        let center = CGPoint(x: standardized.midX, y: standardized.midY)
        return displayContaining(quartzPoint: center, displays: displays)
    }

    /// Crops a Quartz global rectangle from one or more captured display snapshots,
    /// seamlessly compositing multi-monitor selections using the maximum intersecting display scale factor.
    static func cropAndComposite(
        quartzRect: CGRect,
        from displaySnapshots: [(display: DisplayInfo, image: CGImage)]
    ) -> (image: CGImage, scaleFactor: CGFloat, primaryDisplay: DisplayInfo)? {
        let targetRect = quartzRect.standardized
        guard targetRect.width > 0, targetRect.height > 0 else { return nil }

        let intersecting = displaySnapshots.filter { snapshot in
            let inter = targetRect.intersection(snapshot.display.frame)
            return !inter.isNull && inter.width > 0 && inter.height > 0
        }
        guard !intersecting.isEmpty else { return nil }

        // Fast path: selection lies entirely on a single display.
        if intersecting.count == 1, let only = intersecting.first {
            let imageSize = CGSize(width: only.image.width, height: only.image.height)
            guard let pixelRect = quartzRectToPixelRect(
                targetRect,
                inDisplayFrame: only.display.frame,
                imagePixelSize: imageSize
            ), let cropped = only.image.cropping(to: pixelRect) else {
                return nil
            }
            let effectiveScale = only.display.frame.width > 0
                ? CGFloat(only.image.width) / only.display.frame.width
                : only.display.backingScaleFactor
            return (cropped, max(1.0, effectiveScale), only.display)
        }

        // Multi-display composite path: render onto a single bitmap at the highest intersecting scale factor.
        let outputScale = intersecting.map { snapshot -> CGFloat in
            if snapshot.display.frame.width > 0 {
                return max(1.0, CGFloat(snapshot.image.width) / snapshot.display.frame.width)
            }
            return max(1.0, snapshot.display.backingScaleFactor)
        }.max() ?? 2.0

        let outWidth = max(1, Int((targetRect.width * outputScale).rounded()))
        let outHeight = max(1, Int((targetRect.height * outputScale).rounded()))

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: outWidth,
                height: outHeight,
                bitsPerComponent: 8,
                bytesPerRow: outWidth * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }

        ctx.interpolationQuality = .high
        ctx.clear(CGRect(x: 0, y: 0, width: outWidth, height: outHeight))

        for snapshot in intersecting {
            let inter = targetRect.intersection(snapshot.display.frame)
            let imageSize = CGSize(width: snapshot.image.width, height: snapshot.image.height)
            guard let srcPixelRect = quartzRectToPixelRect(
                inter,
                inDisplayFrame: snapshot.display.frame,
                imagePixelSize: imageSize
            ), let slice = snapshot.image.cropping(to: srcPixelRect) else {
                continue
            }

            // Convert top-left Quartz destination offset to CGContext bottom-left coordinates.
            let destX = (inter.minX - targetRect.minX) * outputScale
            let destTopY = (inter.minY - targetRect.minY) * outputScale
            let destW = inter.width * outputScale
            let destH = inter.height * outputScale
            let destBottomY = CGFloat(outHeight) - destTopY - destH

            ctx.draw(slice, in: CGRect(x: destX, y: destBottomY, width: destW, height: destH))
        }

        guard let composited = ctx.makeImage() else { return nil }
        let primary = displayIntersectingMost(
            quartzRect: targetRect,
            displays: intersecting.map(\.display)
        ) ?? intersecting[0].display
        return (composited, outputScale, primary)
    }

    private static func squaredDistance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx: CGFloat
        if point.x < rect.minX {
            dx = rect.minX - point.x
        } else if point.x > rect.maxX {
            dx = point.x - rect.maxX
        } else {
            dx = 0
        }

        let dy: CGFloat
        if point.y < rect.minY {
            dy = rect.minY - point.y
        } else if point.y > rect.maxY {
            dy = point.y - rect.maxY
        } else {
            dy = 0
        }

        return dx * dx + dy * dy
    }
}
