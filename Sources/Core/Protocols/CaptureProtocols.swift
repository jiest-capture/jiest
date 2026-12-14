import CoreGraphics
import Foundation

/// Core screen capture service implemented by `capture-eng` in `Sources/Capture/` (SPEC §2).
@MainActor
public protocol ScreenCaptureServicing: AnyObject {
    var lastCapturedRect: CGRect? { get }

    func checkPermissions() async -> PermissionStatus
    func requestScreenRecordingPermission() async -> Bool
    func requestAccessibilityPermission(prompt: Bool) -> Bool

    func availableDisplays() async throws -> [DisplayInfo]
    func availableWindows(excludingSelf: Bool) async throws -> [WindowInfo]

    /// Captures the entire display containing the mouse cursor (or specified `displayID`).
    func captureFullscreen(
        displayID: CGDirectDisplayID?,
        options: CaptureOptions
    ) async throws -> CaptureResult

    /// Interactive Area Capture supporting Advanced (freeze-screen w/ L lens, Z 10x zoom, Cmd slowdown, WASD/arrows, Space window mode) and Legacy modes.
    func captureArea(
        rect: CGRect?,
        options: CaptureOptions
    ) async throws -> CaptureResult

    /// Immediately re-captures `lastCapturedRect`, or falls back to interactive Area Capture if none exists.
    func repeatLastArea(options: CaptureOptions) async throws -> CaptureResult

    /// Immediately captures the frontmost non-Jiest application window with configured `WindowBackgroundStyle`.
    func captureActiveWindow(options: CaptureOptions) async throws -> CaptureResult

    /// Interactive window hover picker. Returns the selected window without capturing an image.
    func pickWindow(options: CaptureOptions) async throws -> WindowInfo

    /// Interactive window hover highlight capture (or direct `windowID`) with configured `WindowBackgroundStyle`.
    func captureAnyWindow(
        windowID: CGWindowID?,
        options: CaptureOptions
    ) async throws -> CaptureResult

    /// Countdown timer (`1...60`s, default `3`s, `Esc` cancel) followed by target capture.
    func captureDelayed(
        seconds: Int,
        target: DelayedCaptureTarget,
        options: CaptureOptions,
        onTick: (@Sendable (Int) -> Void)?
    ) async throws -> CaptureResult
}

/// Automated & manual scrolling capture engine implemented by `capture-eng` in `Sources/Capture/` (SPEC §2.6).
@MainActor
public protocol ScrollingCaptureServicing: AnyObject {
    var isCapturing: Bool { get }

    func startScrollingCapture(
        direction: ScrollDirection,
        in rect: CGRect?,
        options: CaptureOptions,
        onStateChange: @escaping @Sendable (ScrollingCaptureState) -> Void
    ) async throws -> CaptureResult

    func finishScrollingCapture()
    func cancelScrollingCapture()
}

/// Interactive on-screen utilities (Color Picker loupe, Pixel Ruler) implemented by `capture-eng` in `Sources/Capture/` (SPEC §3).
@MainActor
public protocol ScreenUtilityServicing: AnyObject {
    func startColorPicker(format: ColorCopyFormat) async throws -> ColorSample?
    func startPixelRuler(unit: MeasurementUnit) async throws -> PixelMeasurement?
    func sampleColor(at screenPoint: CGPoint) async throws -> BSColor
}

public extension ScreenCaptureServicing {
    func pickWindow(options: CaptureOptions) async throws -> WindowInfo {
        _ = options
        throw JiestError.noWindowAvailable
    }
}

/// Dependency container returned by `CaptureModule.makeServices(...)` in `Sources/Capture/`.
@MainActor
public struct CaptureModuleServices {
    public let screenCapture: any ScreenCaptureServicing
    public let scrollingCapture: any ScrollingCaptureServicing
    public let screenUtilities: any ScreenUtilityServicing

    public init(
        screenCapture: any ScreenCaptureServicing,
        scrollingCapture: any ScrollingCaptureServicing,
        screenUtilities: any ScreenUtilityServicing
    ) {
        self.screenCapture = screenCapture
        self.scrollingCapture = scrollingCapture
        self.screenUtilities = screenUtilities
    }
}
