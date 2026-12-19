import AppKit
import CoreGraphics
import Foundation

/// `ScreenCaptureBackend` implementation that delegates all TCC-sensitive operations
/// (permission checks, ScreenCaptureKit captures, Accessibility scroll injection) to the
/// embedded `JiestHelper.app` subprocess so main app updates or TCC changes never require
/// restarting `Jiest.app`.
@MainActor
internal final class HelperProxyCaptureBackend: ScreenCaptureBackend {
    private let supervisor: HelperProcessSupervisor
    private let fallbackBackend: LiveScreenCaptureBackend
    private let selfPID: pid_t = ProcessInfo.processInfo.processIdentifier

    init(
        supervisor: HelperProcessSupervisor = .shared,
        fallbackBackend: LiveScreenCaptureBackend = LiveScreenCaptureBackend()
    ) {
        self.supervisor = supervisor
        self.fallbackBackend = fallbackBackend
    }

    private var useHelper: Bool {
        supervisor.isHelperAvailable
    }

    func checkPermissions() -> PermissionStatus {
        guard useHelper else { return fallbackBackend.checkPermissions() }
        return supervisor.checkPermissionsSync()
    }

    func scrollingPermissions() async -> PermissionStatus {
        guard useHelper else { return fallbackBackend.checkPermissions() }
        return await supervisor.checkPermissions()
    }

    func postScrollingEvent(at point: CGPoint, deltaPixelsX: Int32, deltaPixelsY: Int32) async -> Bool {
        guard !Task.isCancelled else { return false }
        guard useHelper else {
            return await fallbackBackend.postScrollingEvent(at: point, deltaPixelsX: deltaPixelsX, deltaPixelsY: deltaPixelsY)
        }
        return await supervisor.sendScrollEvent(at: point, deltaPixelsX: deltaPixelsX, deltaPixelsY: deltaPixelsY)
    }

    func requestScreenRecordingPermission() -> Bool {
        guard useHelper else { return fallbackBackend.requestScreenRecordingPermission() }
        return supervisor.requestScreenRecordingSync()
    }

    func requestAccessibilityPermission(prompt: Bool) -> Bool {
        guard useHelper else { return fallbackBackend.requestAccessibilityPermission(prompt: prompt) }
        return supervisor.requestAccessibilitySync(prompt: prompt)
    }

    func primaryDisplayHeight() -> CGFloat {
        fallbackBackend.primaryDisplayHeight()
    }

    func currentMouseLocationQuartz() -> CGPoint {
        fallbackBackend.currentMouseLocationQuartz()
    }

    func frontmostApplicationPID() -> pid_t? {
        fallbackBackend.frontmostApplicationPID()
    }

    func availableDisplays() async throws -> [DisplayInfo] {
        guard useHelper else { return try await fallbackBackend.availableDisplays() }
        let resp = try await supervisor.sendAsync(.availableDisplays, timeoutSeconds: 8.0)
        guard resp.ok, case .displays(let dtos) = resp.payload else {
            return try await fallbackBackend.availableDisplays()
        }
        return dtos.map { dto in
            DisplayInfo(
                displayID: dto.displayID,
                frame: dto.frame.cgRect,
                backingScaleFactor: CGFloat(dto.backingScaleFactor),
                isMain: dto.isMain
            )
        }
    }

    func availableWindows(excludingSelf: Bool) async throws -> [WindowInfo] {
        guard useHelper else { return try await fallbackBackend.availableWindows(excludingSelf: excludingSelf) }
        let resp = try await supervisor.sendAsync(
            .availableWindows(excludingSelf: excludingSelf, callerPID: selfPID),
            timeoutSeconds: 8.0
        )
        guard resp.ok, case .windows(let dtos) = resp.payload else {
            return try await fallbackBackend.availableWindows(excludingSelf: excludingSelf)
        }
        return dtos.map(Self.toWindowInfo)
    }

    func captureDisplay(
        displayID: CGDirectDisplayID,
        includeCursor: Bool,
        excludeSelfWindows: Bool,
        additionalExcludedWindowIDs: Set<CGWindowID>
    ) async throws -> (image: CGImage, display: DisplayInfo) {
        guard useHelper else {
            return try await fallbackBackend.captureDisplay(
                displayID: displayID,
                includeCursor: includeCursor,
                excludeSelfWindows: excludeSelfWindows,
                additionalExcludedWindowIDs: additionalExcludedWindowIDs
            )
        }
        let resp = try await supervisor.sendAsync(
            .captureDisplay(
                displayID: displayID,
                includeCursor: includeCursor,
                excludeSelfWindows: excludeSelfWindows,
                callerPID: selfPID,
                additionalExcludedWindowIDs: Array(additionalExcludedWindowIDs)
            ),
            timeoutSeconds: 15.0
        )
        guard resp.ok, case .capturedDisplay(let dto) = resp.payload else {
            throw Self.mapHelperError(resp)
        }
        guard let image = HelperFrameStore.consumeFrame(dto.frameFile) else {
            throw JiestError.captureFailed("Failed to read captured display frame from JiestHelper.")
        }
        let display = DisplayInfo(
            displayID: dto.display.displayID,
            frame: dto.display.frame.cgRect,
            backingScaleFactor: CGFloat(dto.display.backingScaleFactor),
            isMain: dto.display.isMain
        )
        return (image, display)
    }

    func captureAllDisplays(
        includeCursor: Bool,
        excludeSelfWindows: Bool,
        additionalExcludedWindowIDs: Set<CGWindowID>
    ) async throws -> [(display: DisplayInfo, image: CGImage)] {
        guard useHelper else {
            return try await fallbackBackend.captureAllDisplays(
                includeCursor: includeCursor,
                excludeSelfWindows: excludeSelfWindows,
                additionalExcludedWindowIDs: additionalExcludedWindowIDs
            )
        }
        let resp = try await supervisor.sendAsync(
            .captureAllDisplays(
                includeCursor: includeCursor,
                excludeSelfWindows: excludeSelfWindows,
                callerPID: selfPID,
                additionalExcludedWindowIDs: Array(additionalExcludedWindowIDs)
            ),
            timeoutSeconds: 20.0
        )
        guard resp.ok, case .capturedDisplays(let dtos) = resp.payload else {
            throw Self.mapHelperError(resp)
        }
        var results: [(display: DisplayInfo, image: CGImage)] = []
        results.reserveCapacity(dtos.count)
        for dto in dtos {
            guard let img = HelperFrameStore.consumeFrame(dto.frameFile) else { continue }
            let info = DisplayInfo(
                displayID: dto.display.displayID,
                frame: dto.display.frame.cgRect,
                backingScaleFactor: CGFloat(dto.display.backingScaleFactor),
                isMain: dto.display.isMain
            )
            results.append((info, img))
        }
        guard !results.isEmpty else {
            throw JiestError.noDisplayAvailable
        }
        return results
    }

    func captureScreenRect(
        _ quartzRect: CGRect,
        includeCursor: Bool,
        excludeSelfWindows: Bool,
        additionalExcludedWindowIDs: Set<CGWindowID>
    ) async throws -> (image: CGImage, scaleFactor: CGFloat, displayID: CGDirectDisplayID?) {
        guard useHelper else {
            return try await fallbackBackend.captureScreenRect(
                quartzRect,
                includeCursor: includeCursor,
                excludeSelfWindows: excludeSelfWindows,
                additionalExcludedWindowIDs: additionalExcludedWindowIDs
            )
        }
        let resp = try await supervisor.sendAsync(
            .captureScreenRect(
                quartzRect: HelperRectDTO(quartzRect),
                includeCursor: includeCursor,
                excludeSelfWindows: excludeSelfWindows,
                callerPID: selfPID,
                additionalExcludedWindowIDs: Array(additionalExcludedWindowIDs)
            ),
            timeoutSeconds: 15.0
        )
        guard resp.ok, case .capturedRect(let dto) = resp.payload else {
            throw Self.mapHelperError(resp)
        }
        let decoded = await Task.detached(priority: .userInitiated) {
            HelperFrameStore.consumeFrame(dto.frameFile)
        }.value
        guard let image = decoded else {
            throw JiestError.captureFailed("Failed to read captured rect frame from JiestHelper.")
        }
        return (image, CGFloat(dto.scaleFactor), dto.displayID)
    }

    func captureWindow(
        windowID: CGWindowID,
        style: WindowBackgroundStyle,
        includeCursor: Bool
    ) async throws -> (image: CGImage, windowInfo: WindowInfo, scaleFactor: CGFloat, displayID: CGDirectDisplayID?) {
        guard useHelper else {
            return try await fallbackBackend.captureWindow(
                windowID: windowID,
                style: style,
                includeCursor: includeCursor
            )
        }
        let isSolid: Bool
        if case .solidColor = style { isSolid = true } else { isSolid = false }
        let extraPadding: CGFloat = (style == .wallpaper || isSolid)
            ? WindowBackgroundCompositor.defaultSolidBackdropPaddingPoints
            : 0

        let resp = try await supervisor.sendAsync(
            .captureWindow(
                windowID: windowID,
                trimShadow: style == .trimShadow,
                includeWallpaper: style == .wallpaper,
                wallpaperPaddingPoints: Double(extraPadding),
                includeCursor: includeCursor
            ),
            timeoutSeconds: 15.0
        )
        guard resp.ok, case .capturedWindow(let dto) = resp.payload else {
            throw Self.mapHelperError(resp)
        }
        guard let rawWindowImage = HelperFrameStore.consumeFrame(dto.frameFile) else {
            throw JiestError.captureFailed("Failed to read captured window frame from JiestHelper.")
        }
        let wallpaperImage = dto.wallpaperFile.flatMap { HelperFrameStore.consumeFrame($0) }
        let owningSize: CGSize? = {
            if let w = dto.owningDisplayPixelWidth, let h = dto.owningDisplayPixelHeight {
                return CGSize(width: w, height: h)
            }
            return nil
        }()
        let sanitized = WindowBackgroundCompositor.sanitizeOversizedTransparentCanvas(
            rawWindowImage,
            owningDisplayPixelSize: owningSize,
            isFullscreen: dto.isFullscreen
        )
        guard let composited = WindowBackgroundCompositor.composite(
            windowImage: sanitized,
            style: style,
            scaleFactor: CGFloat(dto.scaleFactor),
            wallpaperImage: wallpaperImage,
            extraPaddingPoints: (style == .wallpaper || isSolid) ? extraPadding : 0
        ) else {
            throw JiestError.captureFailed(L10n.tr("error.capture_window_background_composite_failed"))
        }
        return (composited, Self.toWindowInfo(dto.windowInfo), CGFloat(dto.scaleFactor), dto.displayID)
    }

    func captureRawWindow(
        windowID: CGWindowID,
        trimShadow: Bool,
        includeCursor: Bool
    ) async throws -> (image: CGImage, windowInfo: WindowInfo, scaleFactor: CGFloat, displayID: CGDirectDisplayID?) {
        guard useHelper else {
            return try await fallbackBackend.captureRawWindow(
                windowID: windowID,
                trimShadow: trimShadow,
                includeCursor: includeCursor
            )
        }
        let resp = try await supervisor.sendAsync(
            .captureWindow(
                windowID: windowID,
                trimShadow: trimShadow,
                includeWallpaper: false,
                wallpaperPaddingPoints: 0,
                includeCursor: includeCursor
            ),
            timeoutSeconds: 15.0
        )
        guard resp.ok, case .capturedWindow(let dto) = resp.payload else {
            throw Self.mapHelperError(resp)
        }
        guard let rawWindowImage = HelperFrameStore.consumeFrame(dto.frameFile) else {
            throw JiestError.captureFailed("Failed to read raw window frame from JiestHelper.")
        }
        let owningSize: CGSize? = {
            if let w = dto.owningDisplayPixelWidth, let h = dto.owningDisplayPixelHeight {
                return CGSize(width: w, height: h)
            }
            return nil
        }()
        let sanitized = WindowBackgroundCompositor.sanitizeOversizedTransparentCanvas(
            rawWindowImage,
            owningDisplayPixelSize: owningSize,
            isFullscreen: dto.isFullscreen
        )
        return (sanitized, Self.toWindowInfo(dto.windowInfo), CGFloat(dto.scaleFactor), dto.displayID)
    }

    func captureWallpaperRegion(
        quartzRect: CGRect,
        scaleFactor: CGFloat
    ) async -> CGImage? {
        guard useHelper else {
            return await fallbackBackend.captureWallpaperRegion(quartzRect: quartzRect, scaleFactor: scaleFactor)
        }
        guard let resp = try? await supervisor.sendAsync(
            .captureWallpaperRegion(quartzRect: HelperRectDTO(quartzRect), scaleFactor: Double(scaleFactor)),
            timeoutSeconds: 10.0
        ),
        resp.ok,
        case .optionalFrame(let maybeFrame) = resp.payload,
        let frame = maybeFrame else {
            return nil
        }
        return HelperFrameStore.consumeFrame(frame)
    }

    @discardableResult
    func postScrollWheelEvent(at quartzPoint: CGPoint, deltaPixelsY: Int32) -> Bool {
        guard useHelper else {
            return fallbackBackend.postScrollWheelEvent(at: quartzPoint, deltaPixelsY: deltaPixelsY)
        }
        guard let resp = supervisor.sendSync(
            .postScrollWheel(
                quartzPoint: HelperPointDTO(quartzPoint),
                deltaPixelsX: 0,
                deltaPixelsY: deltaPixelsY,
                moveCursorFirst: true
            ),
            timeoutSeconds: 2.0
        ),
        resp.ok,
        case .bool(let ok) = resp.payload else {
            return false
        }
        return ok
    }

    @discardableResult
    func postScrollWheelEvent(at quartzPoint: CGPoint, deltaPixelsX: Int32, deltaPixelsY: Int32) -> Bool {
        guard useHelper else {
            return fallbackBackend.postScrollWheelEvent(
                at: quartzPoint,
                deltaPixelsX: deltaPixelsX,
                deltaPixelsY: deltaPixelsY
            )
        }
        guard let resp = supervisor.sendSync(
            .postScrollWheel(
                quartzPoint: HelperPointDTO(quartzPoint),
                deltaPixelsX: deltaPixelsX,
                deltaPixelsY: deltaPixelsY,
                moveCursorFirst: false
            ),
            timeoutSeconds: 2.0
        ),
        resp.ok,
        case .bool(let ok) = resp.payload else {
            return false
        }
        return ok
    }

    // MARK: - Mapping Helpers

    private static func toWindowInfo(_ dto: HelperWindowDTO) -> WindowInfo {
        WindowInfo(
            windowID: dto.windowID,
            title: dto.title,
            ownerName: dto.ownerName,
            ownerPID: dto.ownerPID,
            bundleIdentifier: dto.bundleIdentifier,
            frame: dto.frame.cgRect,
            layer: dto.layer,
            isOnScreen: dto.isOnScreen
        )
    }

    private static func mapHelperError(_ resp: HelperIPCResponse) -> JiestError {
        switch resp.errorCode {
        case "screen_recording_denied":
            return .screenRecordingPermissionDenied
        case "accessibility_denied":
            return .accessibilityPermissionDenied
        case "no_display":
            return .noDisplayAvailable
        case "no_window":
            return .noWindowAvailable
        case "invalid_rect":
            return .invalidCaptureRect
        default:
            return .captureFailed(resp.errorMessage ?? "Helper capture failed.")
        }
    }
}
