import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ImageIO
@preconcurrency import ScreenCaptureKit

/// Low-level screen, window, permission, and scroll-event abstraction enabling deterministic
/// unit tests without live TCC Screen Recording prompts while delegating to `ScreenCaptureKit`
/// and `CoreGraphics` in production.
@MainActor
internal protocol ScreenCaptureBackend: AnyObject {
    func checkPermissions() -> PermissionStatus
    func requestScreenRecordingPermission() -> Bool
    func requestAccessibilityPermission(prompt: Bool) -> Bool

    func primaryDisplayHeight() -> CGFloat
    func currentMouseLocationQuartz() -> CGPoint
    func frontmostApplicationPID() -> pid_t?

    func availableDisplays() async throws -> [DisplayInfo]
    func availableWindows(excludingSelf: Bool) async throws -> [WindowInfo]

    func captureDisplay(
        displayID: CGDirectDisplayID,
        includeCursor: Bool,
        excludeSelfWindows: Bool,
        additionalExcludedWindowIDs: Set<CGWindowID>
    ) async throws -> (image: CGImage, display: DisplayInfo)

    func captureAllDisplays(
        includeCursor: Bool,
        excludeSelfWindows: Bool,
        additionalExcludedWindowIDs: Set<CGWindowID>
    ) async throws -> [(display: DisplayInfo, image: CGImage)]

    func captureScreenRect(
        _ quartzRect: CGRect,
        includeCursor: Bool,
        excludeSelfWindows: Bool,
        additionalExcludedWindowIDs: Set<CGWindowID>
    ) async throws -> (image: CGImage, scaleFactor: CGFloat, displayID: CGDirectDisplayID?)

    func captureWindow(
        windowID: CGWindowID,
        style: WindowBackgroundStyle,
        includeCursor: Bool
    ) async throws -> (image: CGImage, windowInfo: WindowInfo, scaleFactor: CGFloat, displayID: CGDirectDisplayID?)

    func captureRawWindow(
        windowID: CGWindowID,
        trimShadow: Bool,
        includeCursor: Bool
    ) async throws -> (image: CGImage, windowInfo: WindowInfo, scaleFactor: CGFloat, displayID: CGDirectDisplayID?)

    func captureWallpaperRegion(
        quartzRect: CGRect,
        scaleFactor: CGFloat
    ) async -> CGImage?

    @discardableResult
    func postScrollWheelEvent(at quartzPoint: CGPoint, deltaPixelsY: Int32) -> Bool

    @discardableResult
    func postScrollWheelEvent(at quartzPoint: CGPoint, deltaPixelsX: Int32, deltaPixelsY: Int32) -> Bool

    func scrollingPermissions() async -> PermissionStatus
    func postScrollingEvent(at point: CGPoint, deltaPixelsX: Int32, deltaPixelsY: Int32) async -> Bool
}

extension ScreenCaptureBackend {
    func scrollingPermissions() async -> PermissionStatus { checkPermissions() }

    func postScrollingEvent(at point: CGPoint, deltaPixelsX: Int32, deltaPixelsY: Int32) async -> Bool {
        guard !Task.isCancelled else { return false }
        if deltaPixelsX == 0 { return postScrollWheelEvent(at: point, deltaPixelsY: deltaPixelsY) }
        return postScrollWheelEvent(at: point, deltaPixelsX: deltaPixelsX, deltaPixelsY: deltaPixelsY)
    }
}

/// Resolved target geometry, DPI scale, and fullscreen classification for single-window captures.
internal struct ResolvedWindowCaptureGeometry: Sendable, Equatable {
    let contentRect: CGRect
    let pixelWidth: Int
    let pixelHeight: Int
    let scale: CGFloat
    let isFullscreen: Bool
    let ignoreShadows: Bool
}

/// Pure, testable geometry & scale resolver for `ScreenCaptureKitBridge.captureWindow`.
internal enum WindowCaptureGeometryResolver {
    static func resolveOwningDisplay(
        windowFrame: CGRect,
        displays: [DisplayInfo]
    ) -> DisplayInfo? {
        guard !displays.isEmpty else { return nil }

        var bestOverlapDisplay: DisplayInfo?
        var bestOverlapArea: CGFloat = 0

        for display in displays {
            let intersection = display.frame.intersection(windowFrame)
            guard !intersection.isNull else { continue }
            let area = intersection.width * intersection.height
            if area > bestOverlapArea {
                bestOverlapArea = area
                bestOverlapDisplay = display
            }
        }

        if let bestOverlapDisplay {
            return bestOverlapDisplay
        }

        return displays.min { lhs, rhs in
            let lDist = hypot(windowFrame.midX - lhs.frame.midX, windowFrame.midY - lhs.frame.midY)
            let rDist = hypot(windowFrame.midX - rhs.frame.midX, windowFrame.midY - rhs.frame.midY)
            return lDist < rDist
        }
    }

    static func isFullscreenWindow(
        windowFrame: CGRect,
        owningDisplayFrame: CGRect?
    ) -> Bool {
        guard let displayFrame = owningDisplayFrame else { return false }
        let intersection = windowFrame.intersection(displayFrame)
        guard !intersection.isNull else { return false }
        let matchesFullWidth = abs(intersection.width - displayFrame.width) <= 4.0
        guard matchesFullWidth else { return false }
        if abs(intersection.height - displayFrame.height) <= 4.0 {
            return true
        }
        // Support macOS notched displays / always-visible fullscreen menu bar where the fullscreen
        // window sits flush against the bottom edge with a 32–120pt top inset.
        let topInset = intersection.minY - displayFrame.minY
        let flushBottom = abs(intersection.maxY - displayFrame.maxY) <= 4.0
        return topInset >= 0 && topInset <= 120.0 && flushBottom && intersection.height >= displayFrame.height * 0.85
    }

    static func resolve(
        windowFrame: CGRect,
        filterContentRect: CGRect,
        filterPointPixelScale: CGFloat,
        owningDisplayFrame: CGRect?,
        owningDisplayScale: CGFloat?,
        trimShadow: Bool
    ) -> ResolvedWindowCaptureGeometry {
        let isFullscreen = isFullscreenWindow(
            windowFrame: windowFrame,
            owningDisplayFrame: owningDisplayFrame
        )

        let scale: CGFloat
        if let owningDisplayScale, owningDisplayScale > 0 {
            scale = owningDisplayScale
        } else if filterPointPixelScale > 0 {
            scale = filterPointPixelScale
        } else {
            scale = 1.0
        }

        let contentRect: CGRect
        if isFullscreen, let displayFrame = owningDisplayFrame {
            contentRect = windowFrame.intersection(displayFrame)
        } else if trimShadow {
            contentRect = windowFrame
        } else if filterContentRect.width > 0,
                  filterContentRect.height > 0,
                  filterContentRect.width <= windowFrame.width + 240.0,
                  filterContentRect.height <= windowFrame.height + 240.0 {
            contentRect = filterContentRect
        } else {
            contentRect = windowFrame
        }

        let pixelWidth = max(1, Int((contentRect.width * scale).rounded()))
        let pixelHeight = max(1, Int((contentRect.height * scale).rounded()))
        let ignoreShadows = isFullscreen || trimShadow

        return ResolvedWindowCaptureGeometry(
            contentRect: contentRect,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            scale: scale,
            isFullscreen: isFullscreen,
            ignoreShadows: ignoreShadows
        )
    }
}

/// Nonisolated bridge isolating ScreenCaptureKit Objective-C reference types from `@MainActor`
/// so all async calls comply strictly with Swift 6 concurrency checking with zero warnings.
private enum ScreenCaptureKitBridge {
    /// Immortal clear CGColor kept alive for `SCStreamConfiguration.backgroundColor` (`unowned(unsafe)`).
    private static let transparentBackgroundColor = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0)

    struct DisplaySnapshot: Sendable {
        let displayID: CGDirectDisplayID
        let frame: CGRect
        let image: CGImage
    }

    struct WindowCaptureOutput: Sendable {
        let windowImage: CGImage
        let wallpaperImage: CGImage?
        let scaleFactor: CGFloat
        let windowInfo: WindowInfo
        let displayID: CGDirectDisplayID?
        let owningDisplayPixelSize: CGSize?
        let isFullscreen: Bool
    }

    static func fetchDisplays(scaleLookup: [CGDirectDisplayID: CGFloat]) async throws -> [DisplayInfo] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let mainID = CGMainDisplayID()
        return content.displays.map { scDisplay in
            let scale = scaleLookup[scDisplay.displayID] ?? 2.0
            return DisplayInfo(
                displayID: scDisplay.displayID,
                frame: scDisplay.frame,
                backingScaleFactor: max(1.0, scale),
                isMain: scDisplay.displayID == mainID
            )
        }
    }

    static func fetchWindows(excludingSelf: Bool, selfPID: pid_t) async throws -> [WindowInfo] {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let minDim = WindowCandidateFilter.minimumSelectableDimension
        let maxLayer = WindowCandidateFilter.maximumSelectableLayer
        return content.windows.compactMap { win -> WindowInfo? in
            guard win.isOnScreen, win.frame.width >= minDim, win.frame.height >= minDim else { return nil }
            let ownerPID = win.owningApplication?.processID ?? 0
            if excludingSelf && ownerPID == selfPID {
                return nil
            }
            guard win.windowLayer >= 0, win.windowLayer < maxLayer else {
                return nil
            }
            return WindowInfo(
                windowID: win.windowID,
                title: win.title ?? "",
                ownerName: win.owningApplication?.applicationName ?? "",
                ownerPID: ownerPID,
                bundleIdentifier: win.owningApplication?.bundleIdentifier,
                frame: win.frame,
                layer: win.windowLayer,
                isOnScreen: win.isOnScreen
            )
        }
    }

    static func captureDisplay(
        displayID: CGDirectDisplayID,
        scaleFactor: CGFloat,
        includeCursor: Bool,
        excludeSelfWindows: Bool,
        selfPID: pid_t,
        additionalExcludedWindowIDs: Set<CGWindowID>
    ) async throws -> DisplaySnapshot {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
            throw JiestError.noDisplayAvailable
        }

        let excluded = content.windows.filter { win in
            if additionalExcludedWindowIDs.contains(win.windowID) {
                return true
            }
            if excludeSelfWindows, win.owningApplication?.processID == selfPID {
                return true
            }
            return false
        }

        let filter = SCContentFilter(display: scDisplay, excludingWindows: excluded)
        let effectiveScale = max(1.0, max(CGFloat(filter.pointPixelScale), scaleFactor))
        let config = SCStreamConfiguration()
        config.width = max(1, Int((scDisplay.frame.width * effectiveScale).rounded()))
        config.height = max(1, Int((scDisplay.frame.height * effectiveScale).rounded()))
        config.showsCursor = includeCursor
        config.captureResolution = .best
        config.scalesToFit = false

        let image: CGImage
        do {
            image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch {
            if #available(macOS 15.2, *) {
                image = try await SCScreenshotManager.captureImage(in: scDisplay.frame)
            } else {
                throw error
            }
        }
        return DisplaySnapshot(displayID: scDisplay.displayID, frame: scDisplay.frame, image: image)
    }

    static func captureAllDisplays(
        scaleLookup: [CGDirectDisplayID: CGFloat],
        includeCursor: Bool,
        excludeSelfWindows: Bool,
        selfPID: pid_t,
        additionalExcludedWindowIDs: Set<CGWindowID>
    ) async throws -> [DisplaySnapshot] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard !content.displays.isEmpty else {
            throw JiestError.noDisplayAvailable
        }

        let excluded = content.windows.filter { win in
            if additionalExcludedWindowIDs.contains(win.windowID) {
                return true
            }
            if excludeSelfWindows, win.owningApplication?.processID == selfPID {
                return true
            }
            return false
        }

        var snapshots: [DisplaySnapshot] = []
        snapshots.reserveCapacity(content.displays.count)

        for scDisplay in content.displays {
            let filter = SCContentFilter(display: scDisplay, excludingWindows: excluded)
            let fallbackScale = scaleLookup[scDisplay.displayID] ?? 2.0
            let effectiveScale = max(1.0, max(CGFloat(filter.pointPixelScale), fallbackScale))

            let config = SCStreamConfiguration()
            config.width = max(1, Int((scDisplay.frame.width * effectiveScale).rounded()))
            config.height = max(1, Int((scDisplay.frame.height * effectiveScale).rounded()))
            config.showsCursor = includeCursor
            config.captureResolution = .best
            config.scalesToFit = false

            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            snapshots.append(DisplaySnapshot(displayID: scDisplay.displayID, frame: scDisplay.frame, image: image))
        }
        return snapshots
    }

    static func captureSubRectOnSingleDisplay(
        displayID: CGDirectDisplayID,
        quartzRect: CGRect,
        scaleFactor: CGFloat,
        includeCursor: Bool,
        excludeSelfWindows: Bool,
        selfPID: pid_t,
        additionalExcludedWindowIDs: Set<CGWindowID>
    ) async throws -> (image: CGImage, scaleFactor: CGFloat, displayID: CGDirectDisplayID) {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) else {
            throw JiestError.noDisplayAvailable
        }

        let inter = quartzRect.standardized.intersection(scDisplay.frame)
        guard !inter.isNull, inter.width > 0, inter.height > 0 else {
            throw JiestError.invalidCaptureRect
        }

        let excluded = content.windows.filter { win in
            if additionalExcludedWindowIDs.contains(win.windowID) {
                return true
            }
            if excludeSelfWindows, win.owningApplication?.processID == selfPID {
                return true
            }
            return false
        }

        let filter = SCContentFilter(display: scDisplay, excludingWindows: excluded)
        let effectiveScale = max(1.0, max(CGFloat(filter.pointPixelScale), scaleFactor))
        let localSourceRect = CGRect(
            x: inter.minX - scDisplay.frame.minX,
            y: inter.minY - scDisplay.frame.minY,
            width: inter.width,
            height: inter.height
        )

        let config = SCStreamConfiguration()
        config.sourceRect = localSourceRect
        config.width = max(1, Int((inter.width * effectiveScale).rounded()))
        config.height = max(1, Int((inter.height * effectiveScale).rounded()))
        config.showsCursor = includeCursor
        config.captureResolution = .best
        config.scalesToFit = false

        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        return (image, effectiveScale, scDisplay.displayID)
    }

    static func captureWindow(
        windowID: CGWindowID,
        style: WindowBackgroundStyle,
        includeCursor: Bool,
        scaleLookup: [CGDirectDisplayID: CGFloat],
        wallpaperPaddingPoints: CGFloat
    ) async throws -> WindowCaptureOutput {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let scWindow = content.windows.first(where: { $0.windowID == windowID }) else {
            throw JiestError.noWindowAvailable
        }

        let mainDisplayID = CGMainDisplayID()
        let displayInfos: [DisplayInfo] = content.displays.map { display in
            DisplayInfo(
                displayID: display.displayID,
                frame: display.frame,
                backingScaleFactor: max(1.0, scaleLookup[display.displayID] ?? 1.0),
                isMain: display.displayID == mainDisplayID
            )
        }
        let resolvedDisplay = WindowCaptureGeometryResolver.resolveOwningDisplay(
            windowFrame: scWindow.frame,
            displays: displayInfos
        )
        let owningDisplay = resolvedDisplay.flatMap { resolved in
            content.displays.first(where: { $0.displayID == resolved.displayID })
        }

        let preliminaryFullscreen = WindowCaptureGeometryResolver.isFullscreenWindow(
            windowFrame: scWindow.frame,
            owningDisplayFrame: owningDisplay?.frame
        )
        let filter: SCContentFilter
        if preliminaryFullscreen, let owningDisplay {
            filter = SCContentFilter(display: owningDisplay, including: [scWindow])
        } else {
            filter = SCContentFilter(desktopIndependentWindow: scWindow)
        }

        let geometry = WindowCaptureGeometryResolver.resolve(
            windowFrame: scWindow.frame,
            filterContentRect: filter.contentRect,
            filterPointPixelScale: CGFloat(filter.pointPixelScale),
            owningDisplayFrame: owningDisplay?.frame,
            owningDisplayScale: owningDisplay.flatMap { scaleLookup[$0.displayID] },
            trimShadow: style == .trimShadow
        )
        let effectiveScale = geometry.scale

        let config = SCStreamConfiguration()
        config.width = geometry.pixelWidth
        config.height = geometry.pixelHeight
        config.showsCursor = includeCursor
        config.captureResolution = .best
        config.scalesToFit = false
        config.shouldBeOpaque = geometry.isFullscreen
        config.backgroundColor = Self.transparentBackgroundColor
        config.ignoreShadowsSingleWindow = geometry.ignoreShadows

        let windowImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)

        // When `.wallpaper` mode is selected, capture the live desktop wallpaper layer behind the window.
        var wallpaperImage: CGImage?
        if style == .wallpaper, let scDisplay = owningDisplay {
            let nonDesktopWindows = content.windows.filter { $0.windowLayer >= 0 }
            let wallpaperFilter = SCContentFilter(display: scDisplay, excludingWindows: nonDesktopWindows)
            if #available(macOS 14.2, *) {
                wallpaperFilter.includeMenuBar = false
            }

            let paddedWindowRect = scWindow.frame
                .insetBy(dx: -wallpaperPaddingPoints, dy: -wallpaperPaddingPoints)
                .intersection(scDisplay.frame)

            if !paddedWindowRect.isNull, paddedWindowRect.width > 2, paddedWindowRect.height > 2 {
                let wpConfig = SCStreamConfiguration()
                wpConfig.sourceRect = CGRect(
                    x: paddedWindowRect.minX - scDisplay.frame.minX,
                    y: paddedWindowRect.minY - scDisplay.frame.minY,
                    width: paddedWindowRect.width,
                    height: paddedWindowRect.height
                )
                wpConfig.width = max(1, Int((paddedWindowRect.width * effectiveScale).rounded()))
                wpConfig.height = max(1, Int((paddedWindowRect.height * effectiveScale).rounded()))
                wpConfig.showsCursor = false
                wpConfig.captureResolution = .best
                wpConfig.scalesToFit = false
                wallpaperImage = try? await SCScreenshotManager.captureImage(
                    contentFilter: wallpaperFilter,
                    configuration: wpConfig
                )
            }
        }

        let info = WindowInfo(
            windowID: scWindow.windowID,
            title: scWindow.title ?? "",
            ownerName: scWindow.owningApplication?.applicationName ?? "",
            ownerPID: scWindow.owningApplication?.processID ?? 0,
            bundleIdentifier: scWindow.owningApplication?.bundleIdentifier,
            frame: scWindow.frame,
            layer: scWindow.windowLayer,
            isOnScreen: scWindow.isOnScreen
        )

        let owningDisplayPixelSize = owningDisplay.map { display in
            CGSize(
                width: (display.frame.width * geometry.scale).rounded(),
                height: (display.frame.height * geometry.scale).rounded()
            )
        }

        return WindowCaptureOutput(
            windowImage: windowImage,
            wallpaperImage: wallpaperImage,
            scaleFactor: geometry.scale,
            windowInfo: info,
            displayID: owningDisplay?.displayID,
            owningDisplayPixelSize: owningDisplayPixelSize,
            isFullscreen: geometry.isFullscreen
        )
    }

    static func captureWallpaperRegion(
        quartzRect: CGRect,
        scaleFactor: CGFloat,
        scaleLookup: [CGDirectDisplayID: CGFloat]
    ) async -> CGImage? {
        let standardized = quartzRect.standardized
        guard !standardized.isNull, !standardized.isInfinite, standardized.width > 2, standardized.height > 2 else {
            return nil
        }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              !content.displays.isEmpty else {
            return nil
        }

        let nonDesktopWindows = content.windows.filter { $0.windowLayer >= 0 }
        let intersecting = content.displays.filter { display in
            let inter = standardized.intersection(display.frame)
            return !inter.isNull && inter.width > 1 && inter.height > 1
        }
        guard !intersecting.isEmpty else { return nil }

        if intersecting.count == 1, let scDisplay = intersecting.first {
            let clipped = standardized.intersection(scDisplay.frame)
            guard !clipped.isNull, clipped.width > 2, clipped.height > 2 else { return nil }
            let wallpaperFilter = SCContentFilter(display: scDisplay, excludingWindows: nonDesktopWindows)
            if #available(macOS 14.2, *) {
                wallpaperFilter.includeMenuBar = false
            }
            let effectiveScale = max(1.0, max(scaleFactor, scaleLookup[scDisplay.displayID] ?? 1.0))
            let wpConfig = SCStreamConfiguration()
            wpConfig.sourceRect = CGRect(
                x: clipped.minX - scDisplay.frame.minX,
                y: clipped.minY - scDisplay.frame.minY,
                width: clipped.width,
                height: clipped.height
            )
            wpConfig.width = max(1, Int((clipped.width * effectiveScale).rounded()))
            wpConfig.height = max(1, Int((clipped.height * effectiveScale).rounded()))
            wpConfig.showsCursor = false
            wpConfig.captureResolution = .best
            wpConfig.scalesToFit = false
            return try? await SCScreenshotManager.captureImage(
                contentFilter: wallpaperFilter,
                configuration: wpConfig
            )
        }

        let mainDisplayID = CGMainDisplayID()
        var snapshots: [(display: DisplayInfo, image: CGImage)] = []
        snapshots.reserveCapacity(intersecting.count)

        for scDisplay in intersecting {
            let wallpaperFilter = SCContentFilter(display: scDisplay, excludingWindows: nonDesktopWindows)
            if #available(macOS 14.2, *) {
                wallpaperFilter.includeMenuBar = false
            }
            let displayScale = max(1.0, scaleLookup[scDisplay.displayID] ?? scaleFactor)
            let wpConfig = SCStreamConfiguration()
            wpConfig.width = max(1, Int((scDisplay.frame.width * displayScale).rounded()))
            wpConfig.height = max(1, Int((scDisplay.frame.height * displayScale).rounded()))
            wpConfig.showsCursor = false
            wpConfig.captureResolution = .best
            wpConfig.scalesToFit = false
            if let img = try? await SCScreenshotManager.captureImage(contentFilter: wallpaperFilter, configuration: wpConfig) {
                let info = DisplayInfo(
                    displayID: scDisplay.displayID,
                    frame: scDisplay.frame,
                    backingScaleFactor: displayScale,
                    isMain: scDisplay.displayID == mainDisplayID
                )
                snapshots.append((info, img))
            }
        }
        guard !snapshots.isEmpty else { return nil }
        return CaptureCoordinateConverter.cropAndComposite(quartzRect: standardized, from: snapshots)?.image
    }
}

/// Production macOS backend powered by `ScreenCaptureKit`, `CoreGraphics`, `ApplicationServices`, and `AppKit`.
@MainActor
internal final class LiveScreenCaptureBackend: ScreenCaptureBackend {
    private let selfPID: pid_t = ProcessInfo.processInfo.processIdentifier
    private var lastExternalFrontmostPID: pid_t?
    nonisolated(unsafe) private var activationObserver: NSObjectProtocol?

    init() {
        if let app = NSWorkspace.shared.frontmostApplication,
           app.processIdentifier != selfPID {
            lastExternalFrontmostPID = app.processIdentifier
        }

        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let pid = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?
                .processIdentifier
            MainActor.assumeIsolated {
                guard let self, let pid, pid != self.selfPID else { return }
                self.lastExternalFrontmostPID = pid
            }
        }
    }

    deinit {
        if let activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
        }
    }

    func checkPermissions() -> PermissionStatus {
        PermissionStatus(
            screenRecordingGranted: CGPreflightScreenCaptureAccess(),
            accessibilityGranted: AXIsProcessTrusted()
        )
    }

    func requestScreenRecordingPermission() -> Bool {
        guard !CaptureRuntimeEnvironment.isUnitTestHost else { return false }
        return CGRequestScreenCaptureAccess()
    }

    func requestAccessibilityPermission(prompt: Bool) -> Bool {
        guard !CaptureRuntimeEnvironment.isUnitTestHost else { return false }
        // String key avoids Swift 6 strict-concurrency warning on mutable C global `kAXTrustedCheckOptionPrompt`.
        let options = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    func primaryDisplayHeight() -> CGFloat {
        CaptureCoordinateConverter.currentPrimaryDisplayHeight()
    }

    func currentMouseLocationQuartz() -> CGPoint {
        CaptureCoordinateConverter.appKitToQuartz(
            point: NSEvent.mouseLocation,
            primaryDisplayHeight: primaryDisplayHeight()
        )
    }

    func frontmostApplicationPID() -> pid_t? {
        guard let app = NSWorkspace.shared.frontmostApplication else {
            return nil
        }
        if app.processIdentifier != selfPID {
            lastExternalFrontmostPID = app.processIdentifier
            return app.processIdentifier
        }
        if let pid = lastExternalFrontmostPID,
           NSRunningApplication(processIdentifier: pid)?.isTerminated == false {
            return pid
        }
        lastExternalFrontmostPID = nil
        return nil
    }

    func availableDisplays() async throws -> [DisplayInfo] {
        let scaleMap = currentDisplayScaleLookup()

        if CGPreflightScreenCaptureAccess() {
            if let scDisplays = try? await ScreenCaptureKitBridge.fetchDisplays(scaleLookup: scaleMap),
               !scDisplays.isEmpty {
                return scDisplays
            }
        }

        // Graceful fallback via NSScreen / CGDisplayBounds (works even before Screen Recording TCC is granted).
        return fallbackDisplaysFromNSScreen()
    }

    func availableWindows(excludingSelf: Bool) async throws -> [WindowInfo] {
        // Use CGWindowListCopyWindowInfo for authoritative front-to-back Z-order across all displays.
        let cgFetch = fetchCGWindowList(excludingSelf: excludingSelf)
        let displays = fallbackDisplaysFromNSScreen()

        var scWindows: [WindowInfo] = []
        if CGPreflightScreenCaptureAccess(),
           let fetched = try? await ScreenCaptureKitBridge.fetchWindows(excludingSelf: excludingSelf, selfPID: selfPID) {
            scWindows = fetched
        }

        return WindowCandidateFilter.mergeAndFilter(
            cgWindows: cgFetch.windows,
            rejectedCGWindowIDs: cgFetch.rejectedWindowIDs,
            scWindows: scWindows,
            displays: displays,
            excludingSelf: excludingSelf,
            selfPID: selfPID
        )
    }

    func captureDisplay(
        displayID: CGDirectDisplayID,
        includeCursor: Bool,
        excludeSelfWindows: Bool,
        additionalExcludedWindowIDs: Set<CGWindowID>
    ) async throws -> (image: CGImage, display: DisplayInfo) {
        try ensureScreenRecordingPermission()

        let scaleMap = currentDisplayScaleLookup()
        let fallbackScale = scaleMap[displayID] ?? 2.0
        do {
            let snapshot = try await ScreenCaptureKitBridge.captureDisplay(
                displayID: displayID,
                scaleFactor: fallbackScale,
                includeCursor: includeCursor,
                excludeSelfWindows: excludeSelfWindows,
                selfPID: selfPID,
                additionalExcludedWindowIDs: additionalExcludedWindowIDs
            )
            let effectiveScale = snapshot.frame.width > 0
                ? max(1.0, CGFloat(snapshot.image.width) / snapshot.frame.width)
                : fallbackScale
            let display = DisplayInfo(
                displayID: snapshot.displayID,
                frame: snapshot.frame,
                backingScaleFactor: effectiveScale,
                isMain: snapshot.displayID == CGMainDisplayID()
            )
            return (snapshot.image, display)
        } catch let error as JiestError {
            throw error
        } catch {
            throw mapCaptureError(error)
        }
    }

    func captureAllDisplays(
        includeCursor: Bool,
        excludeSelfWindows: Bool,
        additionalExcludedWindowIDs: Set<CGWindowID>
    ) async throws -> [(display: DisplayInfo, image: CGImage)] {
        try ensureScreenRecordingPermission()

        let scaleMap = currentDisplayScaleLookup()
        let mainID = CGMainDisplayID()
        do {
            let snapshots = try await ScreenCaptureKitBridge.captureAllDisplays(
                scaleLookup: scaleMap,
                includeCursor: includeCursor,
                excludeSelfWindows: excludeSelfWindows,
                selfPID: selfPID,
                additionalExcludedWindowIDs: additionalExcludedWindowIDs
            )
            return snapshots.map { snap in
                let scale = snap.frame.width > 0
                    ? max(1.0, CGFloat(snap.image.width) / snap.frame.width)
                    : (scaleMap[snap.displayID] ?? 2.0)
                let info = DisplayInfo(
                    displayID: snap.displayID,
                    frame: snap.frame,
                    backingScaleFactor: scale,
                    isMain: snap.displayID == mainID
                )
                return (info, snap.image)
            }
        } catch let error as JiestError {
            throw error
        } catch {
            throw mapCaptureError(error)
        }
    }

    func captureScreenRect(
        _ quartzRect: CGRect,
        includeCursor: Bool,
        excludeSelfWindows: Bool,
        additionalExcludedWindowIDs: Set<CGWindowID>
    ) async throws -> (image: CGImage, scaleFactor: CGFloat, displayID: CGDirectDisplayID?) {
        try ensureScreenRecordingPermission()

        let standardized = quartzRect.standardized
        guard standardized.width > 0, standardized.height > 0 else {
            throw JiestError.invalidCaptureRect
        }

        let displays = try await availableDisplays()
        guard !displays.isEmpty else {
            throw JiestError.noDisplayAvailable
        }

        let intersecting = displays.filter {
            let inter = standardized.intersection($0.frame)
            return !inter.isNull && inter.width > 0 && inter.height > 0
        }
        guard !intersecting.isEmpty else {
            throw JiestError.invalidCaptureRect
        }

        // Fast GPU sub-rect path when rectangle lies on a single display.
        if intersecting.count == 1, let only = intersecting.first {
            do {
                let result = try await ScreenCaptureKitBridge.captureSubRectOnSingleDisplay(
                    displayID: only.displayID,
                    quartzRect: standardized,
                    scaleFactor: only.backingScaleFactor,
                    includeCursor: includeCursor,
                    excludeSelfWindows: excludeSelfWindows,
                    selfPID: selfPID,
                    additionalExcludedWindowIDs: additionalExcludedWindowIDs
                )
                return (result.image, result.scaleFactor, result.displayID)
            } catch {
                // Fall back to full-display capture + crop if sub-rect capture fails.
                let (fullImage, displayInfo) = try await captureDisplay(
                    displayID: only.displayID,
                    includeCursor: includeCursor,
                    excludeSelfWindows: excludeSelfWindows,
                    additionalExcludedWindowIDs: additionalExcludedWindowIDs
                )
                guard let cropped = CaptureCoordinateConverter.cropAndComposite(
                    quartzRect: standardized,
                    from: [(displayInfo, fullImage)]
                ) else {
                    throw JiestError.captureFailed(L10n.tr("error.capture_crop_failed"))
                }
                return (cropped.image, cropped.scaleFactor, cropped.primaryDisplay.displayID)
            }
        }

        // Multi-display spanning rect: capture intersecting displays and composite seamlessly.
        var snapshots: [(display: DisplayInfo, image: CGImage)] = []
        for display in intersecting {
            let captured = try await captureDisplay(
                displayID: display.displayID,
                includeCursor: includeCursor,
                excludeSelfWindows: excludeSelfWindows,
                additionalExcludedWindowIDs: additionalExcludedWindowIDs
            )
            snapshots.append((captured.display, captured.image))
        }
        guard let composited = CaptureCoordinateConverter.cropAndComposite(
            quartzRect: standardized,
            from: snapshots
        ) else {
            throw JiestError.captureFailed(L10n.tr("error.capture_multidisplay_composite_failed"))
        }
        return (composited.image, composited.scaleFactor, composited.primaryDisplay.displayID)
    }

    func captureWindow(
        windowID: CGWindowID,
        style: WindowBackgroundStyle,
        includeCursor: Bool
    ) async throws -> (image: CGImage, windowInfo: WindowInfo, scaleFactor: CGFloat, displayID: CGDirectDisplayID?) {
        try ensureScreenRecordingPermission()

        let scaleMap = currentDisplayScaleLookup()
        let extraPadding: CGFloat = (style == .wallpaper || isSolidColor(style))
            ? WindowBackgroundCompositor.defaultSolidBackdropPaddingPoints
            : 0

        do {
            let output = try await ScreenCaptureKitBridge.captureWindow(
                windowID: windowID,
                style: style,
                includeCursor: includeCursor,
                scaleLookup: scaleMap,
                wallpaperPaddingPoints: extraPadding
            )

            // Fallback to reading NSWorkspace wallpaper image if ScreenCaptureKit wallpaper capture was nil.
            var wallpaperImage = output.wallpaperImage
            if style == .wallpaper && wallpaperImage == nil, let displayID = output.displayID {
                wallpaperImage = loadDesktopWallpaperFallback(for: displayID)
            }

            let sanitizedWindowImage = WindowBackgroundCompositor.sanitizeOversizedTransparentCanvas(
                output.windowImage,
                owningDisplayPixelSize: output.owningDisplayPixelSize,
                isFullscreen: output.isFullscreen
            )
            guard let composited = WindowBackgroundCompositor.composite(
                windowImage: sanitizedWindowImage,
                style: style,
                scaleFactor: output.scaleFactor,
                wallpaperImage: wallpaperImage,
                extraPaddingPoints: (style == .wallpaper || isSolidColor(style)) ? extraPadding : 0
            ) else {
                throw JiestError.captureFailed(L10n.tr("error.capture_window_background_composite_failed"))
            }

            return (composited, output.windowInfo, output.scaleFactor, output.displayID)
        } catch let error as JiestError {
            throw error
        } catch {
            throw mapCaptureError(error)
        }
    }

    func captureRawWindow(
        windowID: CGWindowID,
        trimShadow: Bool,
        includeCursor: Bool
    ) async throws -> (image: CGImage, windowInfo: WindowInfo, scaleFactor: CGFloat, displayID: CGDirectDisplayID?) {
        try ensureScreenRecordingPermission()
        let scaleMap = currentDisplayScaleLookup()
        do {
            let output = try await ScreenCaptureKitBridge.captureWindow(
                windowID: windowID,
                style: trimShadow ? .trimShadow : .transparent,
                includeCursor: includeCursor,
                scaleLookup: scaleMap,
                wallpaperPaddingPoints: 0
            )
            let sanitized = WindowBackgroundCompositor.sanitizeOversizedTransparentCanvas(
                output.windowImage,
                owningDisplayPixelSize: output.owningDisplayPixelSize,
                isFullscreen: output.isFullscreen
            )
            return (sanitized, output.windowInfo, output.scaleFactor, output.displayID)
        } catch let error as JiestError {
            throw error
        } catch {
            throw mapCaptureError(error)
        }
    }

    func captureWallpaperRegion(
        quartzRect: CGRect,
        scaleFactor: CGFloat
    ) async -> CGImage? {
        guard CGPreflightScreenCaptureAccess() else { return nil }
        let scaleMap = currentDisplayScaleLookup()
        if let captured = await ScreenCaptureKitBridge.captureWallpaperRegion(
            quartzRect: quartzRect,
            scaleFactor: scaleFactor,
            scaleLookup: scaleMap
        ) {
            return captured
        }
        let displays = fallbackDisplaysFromNSScreen()
        if let display = CaptureCoordinateConverter.displayIntersectingMost(quartzRect: quartzRect, displays: displays) {
            return loadDesktopWallpaperFallback(for: display.displayID)
        }
        return nil
    }

    @discardableResult
    func postScrollWheelEvent(at quartzPoint: CGPoint, deltaPixelsY: Int32) -> Bool {
        guard !CaptureRuntimeEnvironment.isUnitTestHost, AXIsProcessTrusted() else { return false }

        // Ensure cursor hovers over the scrollable region so macOS dispatches the wheel event to the target view.
        if let moveEvent = CGEvent(
            mouseEventSource: nil,
            mouseType: .mouseMoved,
            mouseCursorPosition: quartzPoint,
            mouseButton: .left
        ) {
            moveEvent.post(tap: .cghidEventTap)
        }

        guard let scrollEvent = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 1,
            wheel1: deltaPixelsY,
            wheel2: 0,
            wheel3: 0
        ) else {
            return false
        }
        scrollEvent.location = quartzPoint
        scrollEvent.post(tap: .cghidEventTap)
        return true
    }

    @discardableResult
    func postScrollWheelEvent(at quartzPoint: CGPoint, deltaPixelsX: Int32, deltaPixelsY: Int32) -> Bool {
        guard !CaptureRuntimeEnvironment.isUnitTestHost, AXIsProcessTrusted() else { return false }
        guard let scrollEvent = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 2,
            wheel1: deltaPixelsY,
            wheel2: deltaPixelsX,
            wheel3: 0
        ) else {
            return false
        }
        scrollEvent.location = quartzPoint
        scrollEvent.post(tap: .cghidEventTap)
        return true
    }

    // MARK: - Helpers

    private func ensureScreenRecordingPermission() throws {
        guard CGPreflightScreenCaptureAccess() else {
            throw JiestError.screenRecordingPermissionDenied
        }
    }

    private func isSolidColor(_ style: WindowBackgroundStyle) -> Bool {
        if case .solidColor = style { return true }
        return false
    }

    private func mapCaptureError(_ error: Error) -> JiestError {
        if !CGPreflightScreenCaptureAccess() {
            return .screenRecordingPermissionDenied
        }
        let nsError = error as NSError
        // SCStreamErrorCode.userDeclined == -3801
        if nsError.domain == SCStreamErrorDomain && nsError.code == -3801 {
            return .screenRecordingPermissionDenied
        }
        return .captureFailed(error.localizedDescription)
    }

    private func currentDisplayScaleLookup() -> [CGDirectDisplayID: CGFloat] {
        var lookup: [CGDirectDisplayID: CGFloat] = [:]
        for screen in NSScreen.screens {
            if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                lookup[CGDirectDisplayID(num.uint32Value)] = max(1.0, screen.backingScaleFactor)
            }
        }
        return lookup
    }

    private func fallbackDisplaysFromNSScreen() -> [DisplayInfo] {
        let mainID = CGMainDisplayID()
        let primaryH = primaryDisplayHeight()
        return NSScreen.screens.compactMap { screen in
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return nil
            }
            let displayID = CGDirectDisplayID(num.uint32Value)
            let cgBounds = CGDisplayBounds(displayID)
            let frame = (cgBounds.width > 0 && cgBounds.height > 0)
                ? cgBounds
                : CaptureCoordinateConverter.appKitToQuartz(rect: screen.frame, primaryDisplayHeight: primaryH)
            return DisplayInfo(
                displayID: displayID,
                frame: frame,
                backingScaleFactor: max(1.0, screen.backingScaleFactor),
                isMain: displayID == mainID
            )
        }
    }

    private func fetchCGWindowList(excludingSelf: Bool) -> (windows: [WindowInfo], rejectedWindowIDs: Set<CGWindowID>) {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return ([], [])
        }

        let minDim = WindowCandidateFilter.minimumSelectableDimension
        let maxLayer = WindowCandidateFilter.maximumSelectableLayer
        var result: [WindowInfo] = []
        result.reserveCapacity(rawList.count)
        var rejected = Set<CGWindowID>()

        for dict in rawList {
            guard let windowNumber = dict[kCGWindowNumber as String] as? UInt32 else {
                continue
            }
            let windowID = CGWindowID(windowNumber)

            guard let ownerPIDNum = dict[kCGWindowOwnerPID as String] as? Int32,
                  let boundsDict = dict[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
                rejected.insert(windowID)
                continue
            }

            let layer = (dict[kCGWindowLayer as String] as? Int) ?? 0
            let alpha = (dict[kCGWindowAlpha as String] as? Double) ?? 1.0
            let isOnScreen = (dict[kCGWindowIsOnscreen as String] as? Bool) ?? true
            // `kCGWindowSharingNone == 0`: skip windows explicitly marked non-shareable (`sharingType = .none`).
            let sharingState = (dict[kCGWindowSharingState as String] as? Int) ?? 1

            guard isOnScreen,
                  sharingState != 0,
                  alpha > 0.05,
                  bounds.width >= minDim,
                  bounds.height >= minDim,
                  layer >= 0,
                  layer < maxLayer else {
                rejected.insert(windowID)
                continue
            }
            if excludingSelf && ownerPIDNum == selfPID {
                rejected.insert(windowID)
                continue
            }

            let ownerName = (dict[kCGWindowOwnerName as String] as? String) ?? ""
            let title = (dict[kCGWindowName as String] as? String) ?? ""
            let bundleID = NSRunningApplication(processIdentifier: ownerPIDNum)?.bundleIdentifier

            result.append(
                WindowInfo(
                    windowID: windowID,
                    title: title,
                    ownerName: ownerName,
                    ownerPID: ownerPIDNum,
                    bundleIdentifier: bundleID,
                    frame: bounds,
                    layer: layer,
                    isOnScreen: isOnScreen
                )
            )
        }
        return (result, rejected)
    }

    private func loadDesktopWallpaperFallback(for displayID: CGDirectDisplayID) -> CGImage? {
        guard let screen = NSScreen.screens.first(where: { screen in
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
        }),
        let url = NSWorkspace.shared.desktopImageURL(for: screen),
        let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}
