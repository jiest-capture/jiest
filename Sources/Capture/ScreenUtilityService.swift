import AppKit
import CoreGraphics
import Foundation

/// Production `@MainActor` implementation of `ScreenUtilityServicing` (SPEC §3):
/// - Interactive on-screen Color Picker magnifying loupe (`startColorPicker(format:)`)
/// - Interactive on-screen Edge-Detecting Pixel Ruler (`startPixelRuler(unit:)`)
/// - Direct screen pixel color sampling (`sampleColor(at:)`)
@MainActor
internal final class ScreenUtilityService: ScreenUtilityServicing {
    private let backend: any ScreenCaptureBackend
    private let presentInteractiveUI: Bool
    private let copyPickedColorToClipboard: Bool

    private var activeColorPicker: ColorPickerOverlayCoordinator?
    private var activePixelRuler: PixelRulerOverlayCoordinator?

    init(
        backend: any ScreenCaptureBackend = LiveScreenCaptureBackend(),
        presentInteractiveUI: Bool = true,
        copyPickedColorToClipboard: Bool = true
    ) {
        self.backend = backend
        self.presentInteractiveUI = presentInteractiveUI
        self.copyPickedColorToClipboard = copyPickedColorToClipboard
    }

    func startColorPicker(format: ColorCopyFormat) async throws -> ColorSample? {
        cancelActiveUtilities()

        guard await backend.checkPermissions().screenRecordingGranted else {
            throw JiestError.screenRecordingPermissionDenied
        }
        guard presentInteractiveUI else {
            throw JiestError.captureCancelled
        }

        let snapshots = try await backend.captureAllDisplays(
            includeCursor: false,
            excludeSelfWindows: true,
            additionalExcludedWindowIDs: []
        )
        guard !snapshots.isEmpty else {
            throw JiestError.noDisplayAvailable
        }

        let coordinator = ColorPickerOverlayCoordinator(
            displaySnapshots: snapshots,
            primaryDisplayHeight: backend.primaryDisplayHeight(),
            initialMouseQuartz: backend.currentMouseLocationQuartz(),
            format: format
        )
        activeColorPicker = coordinator
        let sample = await coordinator.run()
        activeColorPicker = nil

        guard let sample else {
            throw JiestError.captureCancelled
        }

        if copyPickedColorToClipboard {
            let pb = UIRuntimeEnvironment.pasteboard
            pb.clearContents()
            pb.setString(sample.formattedValue, forType: .string)
        }
        return sample
    }

    func startPixelRuler(unit: MeasurementUnit) async throws -> PixelMeasurement? {
        cancelActiveUtilities()

        guard await backend.checkPermissions().screenRecordingGranted else {
            throw JiestError.screenRecordingPermissionDenied
        }
        guard presentInteractiveUI else {
            throw JiestError.captureCancelled
        }

        let snapshots = try await backend.captureAllDisplays(
            includeCursor: false,
            excludeSelfWindows: true,
            additionalExcludedWindowIDs: []
        )
        guard !snapshots.isEmpty else {
            throw JiestError.noDisplayAvailable
        }

        let coordinator = PixelRulerOverlayCoordinator(
            displaySnapshots: snapshots,
            primaryDisplayHeight: backend.primaryDisplayHeight(),
            initialMouseQuartz: backend.currentMouseLocationQuartz(),
            unit: unit
        )
        activePixelRuler = coordinator
        let measurement = await coordinator.run()
        activePixelRuler = nil

        guard let measurement else {
            throw JiestError.captureCancelled
        }
        return measurement
    }

    func sampleColor(at screenPoint: CGPoint) async throws -> BSColor {
        guard await backend.checkPermissions().screenRecordingGranted else {
            throw JiestError.screenRecordingPermissionDenied
        }

        let displays = try await backend.availableDisplays()
        guard let targetDisplay = CaptureCoordinateConverter.displayContaining(
            quartzPoint: screenPoint,
            displays: displays
        ) else {
            throw JiestError.noDisplayAvailable
        }

        // Clamp sample coordinate inside target display bounds so edge pixels never fail.
        let clampedX = min(max(targetDisplay.frame.minX, screenPoint.x), targetDisplay.frame.maxX - 1)
        let clampedY = min(max(targetDisplay.frame.minY, screenPoint.y), targetDisplay.frame.maxY - 1)
        let sampleRect = CGRect(x: clampedX, y: clampedY, width: 1, height: 1)

        if let captured = try? await backend.captureScreenRect(
            sampleRect,
            includeCursor: false,
            excludeSelfWindows: true,
            additionalExcludedWindowIDs: []
        ), let color = CapturePixelBuffer.sampleSinglePixel(from: captured.image, x: 0, y: 0) {
            return color
        }

        // Fallback: capture full display and sample the exact pixel coordinate.
        let (displayImage, displayInfo) = try await backend.captureDisplay(
            displayID: targetDisplay.displayID,
            includeCursor: false,
            excludeSelfWindows: true,
            additionalExcludedWindowIDs: []
        )
        let imgSize = CGSize(width: displayImage.width, height: displayImage.height)
        guard let pixelPt = CaptureCoordinateConverter.quartzPointToPixelPoint(
            CGPoint(x: clampedX, y: clampedY),
            inDisplayFrame: displayInfo.frame,
            imagePixelSize: imgSize
        ), let color = CapturePixelBuffer.sampleSinglePixel(
            from: displayImage,
            x: Int(pixelPt.x),
            y: Int(pixelPt.y)
        ) else {
            throw JiestError.captureFailed(
                L10n.tr(
                    "error.capture_color_sample_failed",
                    Int(screenPoint.x.rounded()),
                    Int(screenPoint.y.rounded())
                )
            )
        }
        return color
    }

    private func cancelActiveUtilities() {
        activeColorPicker?.cancel()
        activeColorPicker = nil
        activePixelRuler?.cancel()
        activePixelRuler = nil
    }
}
