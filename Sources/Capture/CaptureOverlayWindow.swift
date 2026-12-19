import AppKit
import CoreGraphics
import Foundation

/// Full-screen borderless overlay window used for Area Capture, Window Picker, Color Picker,
/// and Screen Pixel Ruler overlays.
/// Configured with `sharingType = .none` so it is excluded from captures, and overrides
/// `canBecomeKey` / `canBecomeMain` so keyboard shortcuts (`Esc`, `L`, `Z`, `WASD`, `Space`, `P`)
/// work reliably even when Jiest runs as an `LSUIElement` menu bar app.
@MainActor
internal final class CaptureOverlayWindow: NSWindow {
    let displayInfo: DisplayInfo
    var onKeyDown: (@MainActor (NSEvent) -> Bool)?
    var onCancel: (@MainActor () -> Void)?

    init(displayInfo: DisplayInfo, appKitFrame: CGRect, isOpaque: Bool) {
        self.displayInfo = displayInfo
        super.init(
            contentRect: appKitFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        self.setFrame(appKitFrame, display: false)
        self.isOpaque = isOpaque
        self.backgroundColor = isOpaque ? .black : .clear
        self.hasShadow = false
        self.level = .screenSaver
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        self.sharingType = .none
        self.acceptsMouseMovedEvents = true
        self.ignoresMouseEvents = CaptureRuntimeEnvironment.isUnitTestHost
        self.isReleasedWhenClosed = false
        self.animationBehavior = .none
    }

    override var canBecomeKey: Bool { !CaptureRuntimeEnvironment.isUnitTestHost }
    override var canBecomeMain: Bool { !CaptureRuntimeEnvironment.isUnitTestHost }

    override func keyDown(with event: NSEvent) {
        if EscapeKeyMonitor.isEscapeOrCancelEvent(event) {
            onCancel?()
            return
        }
        if let onKeyDown, onKeyDown(event) {
            return
        }
        // Swallow unhandled keystrokes silently while fullscreen capture overlay is active (no system beep).
    }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if EscapeKeyMonitor.isEscapeOrCancelEvent(event) {
            onCancel?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Non-activating translucent HUD panel used for Delayed Capture countdown pill and
/// Scrolling Capture live status HUD. Excluded from screen captures (`sharingType = .none`)
/// and never steals keyboard focus from the application being captured.
@MainActor
internal final class CaptureHUDPanel: NSPanel {
    init(contentRect: CGRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.isFloatingPanel = true
        self.becomesKeyOnlyIfNeeded = true
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.level = .statusBar
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        self.sharingType = .none
        self.isReleasedWhenClosed = false
        self.hidesOnDeactivate = false
        self.isMovableByWindowBackground = true
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Helper for cleanly drawing rounded pill badges with crisp typography inside overlay `NSView`s.
@MainActor
internal enum OverlayDrawingHelpers {
    static func measurePillBadgeSize(
        text: String,
        fontSize: CGFloat = 12,
        paddingX: CGFloat = 10,
        paddingY: CGFloat = 5
    ) -> CGSize {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: fontSize, weight: .medium)
        ]
        let textSize = NSAttributedString(string: text, attributes: attributes).size()
        return CGSize(
            width: ceil(textSize.width) + paddingX * 2,
            height: ceil(textSize.height) + paddingY * 2
        )
    }

    static func drawPillBadge(
        text: String,
        at origin: CGPoint,
        in context: CGContext,
        fontSize: CGFloat = 12,
        backgroundColor: NSColor = NSColor(calibratedWhite: 0.08, alpha: 0.86),
        textColor: NSColor = .white,
        borderColor: NSColor = NSColor(calibratedWhite: 1.0, alpha: 0.18),
        paddingX: CGFloat = 10,
        paddingY: CGFloat = 5,
        clampBounds: CGRect? = nil
    ) -> CGRect {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: fontSize, weight: .medium),
            .foregroundColor: textColor
        ]
        let attributed = NSAttributedString(string: text, attributes: attributes)
        let textSize = attributed.size()
        let pillSize = CGSize(
            width: ceil(textSize.width) + paddingX * 2,
            height: ceil(textSize.height) + paddingY * 2
        )

        var rect = CGRect(origin: origin, size: pillSize)
        if let bounds = clampBounds {
            rect.origin.x = min(max(bounds.minX + 8, rect.origin.x), bounds.maxX - rect.width - 8)
            rect.origin.y = min(max(bounds.minY + 8, rect.origin.y), bounds.maxY - rect.height - 8)
        }

        let radius = min(8, rect.height / 2)
        let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

        context.saveGState()
        context.setFillColor(backgroundColor.cgColor)
        context.addPath(path)
        context.fillPath()

        context.setStrokeColor(borderColor.cgColor)
        context.setLineWidth(1.0)
        context.addPath(path)
        context.strokePath()
        context.restoreGState()

        let textRect = CGRect(
            x: rect.minX + paddingX,
            y: rect.minY + (rect.height - textSize.height) / 2.0,
            width: textSize.width,
            height: textSize.height
        )
        attributed.draw(in: textRect)
        return rect
    }

    /// Draws a circular magnifying loupe with crisp pixel grid, highlighted center pixel reticle,
    /// and a dark glass info pill underneath showing live color + coordinates.
    static func drawMagnifyingLoupe(
        in context: CGContext,
        viewBounds: CGRect,
        cursorViewPoint: CGPoint,
        displayImage: CGImage,
        pixelBuffer: CapturePixelBuffer?,
        displayFrame: CGRect,
        colorFormat: ColorCopyFormat,
        loupeDiameter: CGFloat = 148,
        gridCells: Int = 15,
        extraHint: String? = nil
    ) {
        let imgW = CGFloat(displayImage.width)
        let imgH = CGFloat(displayImage.height)
        guard imgW > 0, imgH > 0, displayFrame.width > 0, displayFrame.height > 0 else { return }

        let scaleX = imgW / displayFrame.width
        let scaleY = imgH / displayFrame.height
        let centerPX = min(max(0, Int((cursorViewPoint.x * scaleX).rounded(.down))), displayImage.width - 1)
        let centerPY = min(max(0, Int((cursorViewPoint.y * scaleY).rounded(.down))), displayImage.height - 1)

        // Position loupe neatly offset from cursor, flipping to opposite side near screen edges.
        let offset: CGFloat = 24
        var loupeX = cursorViewPoint.x + offset
        var loupeY = cursorViewPoint.y + offset
        let totalHeight = loupeDiameter + 44
        if loupeX + loupeDiameter + 12 > viewBounds.maxX {
            loupeX = cursorViewPoint.x - offset - loupeDiameter
        }
        if loupeY + totalHeight + 12 > viewBounds.maxY {
            loupeY = cursorViewPoint.y - offset - totalHeight
        }
        loupeX = min(max(12, loupeX), viewBounds.maxX - loupeDiameter - 12)
        loupeY = min(max(12, loupeY), viewBounds.maxY - totalHeight - 12)

        let loupeRect = CGRect(x: loupeX, y: loupeY, width: loupeDiameter, height: loupeDiameter)
        let halfCells = gridCells / 2
        let cellSize = loupeDiameter / CGFloat(gridCells)

        // Outer shadow & circular clip
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: 6), blur: 18, color: NSColor.black.withAlphaComponent(0.45).cgColor)
        context.setFillColor(NSColor(calibratedWhite: 0.1, alpha: 1.0).cgColor)
        context.fillEllipse(in: loupeRect)
        context.restoreGState()

        context.saveGState()
        context.addEllipse(in: loupeRect)
        context.clip()

        // Draw magnified pixel grid directly from pixel buffer, or lazily decode only the tiny
        // `gridCells × gridCells` (e.g. 15×15 = 900B) neighborhood around the cursor so overlays
        // never stall the main thread copying full 4K/5K display buffers upfront.
        let patchOriginX: Int
        let patchOriginY: Int
        let activeBuffer: CapturePixelBuffer?
        if let pixelBuffer {
            patchOriginX = 0
            patchOriginY = 0
            activeBuffer = pixelBuffer
        } else {
            let cropMinX = max(0, centerPX - halfCells)
            let cropMinY = max(0, centerPY - halfCells)
            let cropMaxX = min(displayImage.width, centerPX + halfCells + 1)
            let cropMaxY = min(displayImage.height, centerPY + halfCells + 1)
            let cropRect = CGRect(
                x: cropMinX,
                y: cropMinY,
                width: max(0, cropMaxX - cropMinX),
                height: max(0, cropMaxY - cropMinY)
            )
            if cropRect.width > 0, cropRect.height > 0,
               let cropped = displayImage.cropping(to: cropRect),
               let tinyBuffer = CapturePixelBuffer(cgImage: cropped) {
                patchOriginX = cropMinX
                patchOriginY = cropMinY
                activeBuffer = tinyBuffer
            } else {
                patchOriginX = 0
                patchOriginY = 0
                activeBuffer = nil
            }
        }

        for dy in -halfCells...halfCells {
            for dx in -halfCells...halfCells {
                let px = centerPX + dx
                let py = centerPY + dy
                let cellRect = CGRect(
                    x: loupeRect.minX + CGFloat(dx + halfCells) * cellSize,
                    y: loupeRect.minY + CGFloat(dy + halfCells) * cellSize,
                    width: cellSize + 0.5,
                    height: cellSize + 0.5
                )
                let bx = px - patchOriginX
                let by = py - patchOriginY
                if px >= 0, px < displayImage.width,
                   py >= 0, py < displayImage.height,
                   let buffer = activeBuffer,
                   bx >= 0, bx < buffer.width,
                   by >= 0, by < buffer.height {
                    let c = buffer.color(atX: bx, y: by)
                    context.setFillColor(c.cgColor)
                } else {
                    context.setFillColor(NSColor(calibratedWhite: 0.12, alpha: 1).cgColor)
                }
                context.fill(cellRect)
            }
        }

        // Crisp 1px pixel grid hairlines
        context.setStrokeColor(NSColor(calibratedWhite: 0.5, alpha: 0.25).cgColor)
        context.setLineWidth(0.5)
        for i in 1..<gridCells {
            let offsetPos = CGFloat(i) * cellSize
            context.move(to: CGPoint(x: loupeRect.minX + offsetPos, y: loupeRect.minY))
            context.addLine(to: CGPoint(x: loupeRect.minX + offsetPos, y: loupeRect.maxY))
            context.move(to: CGPoint(x: loupeRect.minX, y: loupeRect.minY + offsetPos))
            context.addLine(to: CGPoint(x: loupeRect.maxX, y: loupeRect.minY + offsetPos))
        }
        context.strokePath()

        // Center pixel highlight reticle
        let centerCellRect = CGRect(
            x: loupeRect.minX + CGFloat(halfCells) * cellSize,
            y: loupeRect.minY + CGFloat(halfCells) * cellSize,
            width: cellSize,
            height: cellSize
        )
        context.setStrokeColor(NSColor.black.withAlphaComponent(0.9).cgColor)
        context.setLineWidth(2.2)
        context.stroke(centerCellRect.insetBy(dx: -0.5, dy: -0.5))
        context.setStrokeColor(NSColor.white.cgColor)
        context.setLineWidth(1.2)
        context.stroke(centerCellRect)

        context.restoreGState()

        // Crisp circular ring border
        context.saveGState()
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.92).cgColor)
        context.setLineWidth(2.2)
        context.strokeEllipse(in: loupeRect.insetBy(dx: 1, dy: 1))
        context.setStrokeColor(NSColor.black.withAlphaComponent(0.35).cgColor)
        context.setLineWidth(1.0)
        context.strokeEllipse(in: loupeRect)
        context.restoreGState()

        // Live color swatch + formatted readout pill directly underneath loupe
        let centerBX = centerPX - patchOriginX
        let centerBY = centerPY - patchOriginY
        let sampledColor: BSColor
        if let buffer = activeBuffer,
           centerBX >= 0, centerBX < buffer.width,
           centerBY >= 0, centerBY < buffer.height {
            sampledColor = buffer.color(atX: centerBX, y: centerBY)
        } else {
            sampledColor = CapturePixelBuffer.sampleSinglePixel(from: displayImage, x: centerPX, y: centerPY) ?? .black
        }
        let formatted = colorFormat.format(sampledColor)
        let labelText = extraHint != nil
            ? "   \(formatted)  (\(centerPX), \(centerPY))  ·  \(extraHint!)"
            : "   \(formatted)  (\(centerPX), \(centerPY))"

        let pillSize = measurePillBadgeSize(text: labelText, fontSize: 11.5)
        let pillX = loupeRect.midX - pillSize.width / 2
        let bottomSafeLimit = viewBounds.maxY - 56
        let pillY: CGFloat
        if loupeRect.maxY + 8 + pillSize.height > bottomSafeLimit,
           loupeRect.minY - 8 - pillSize.height >= viewBounds.minY + 12 {
            pillY = loupeRect.minY - 8 - pillSize.height
        } else {
            pillY = loupeRect.maxY + 8
        }
        let pillOrigin = CGPoint(x: pillX, y: pillY)
        let pillRect = drawPillBadge(
            text: labelText,
            at: pillOrigin,
            in: context,
            fontSize: 11.5,
            clampBounds: viewBounds
        )

        // Color swatch dot on the left inside the pill
        let swatchRect = CGRect(x: pillRect.minX + 8, y: pillRect.midY - 5.5, width: 11, height: 11)
        context.saveGState()
        context.setFillColor(sampledColor.cgColor)
        context.fillEllipse(in: swatchRect)
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.85).cgColor)
        context.setLineWidth(1.0)
        context.strokeEllipse(in: swatchRect)
        context.restoreGState()
    }
}
