import AppKit
import CoreGraphics
import Foundation

/// Production `@MainActor` implementation of `ScreenCaptureServicing` (SPEC §2).
@MainActor
internal final class ScreenCaptureService: ScreenCaptureServicing {
    static let lastCapturedRectStorageKey = "com.jiest.capture.lastCapturedRect.v1"

    private let preferencesStore: PreferencesStore
    private let backend: any ScreenCaptureBackend
    private let userDefaults: UserDefaults
    private let presentInteractiveUI: Bool
    private let delayedTickDuration: Duration

    private var activeAreaOverlay: AreaCaptureOverlayCoordinator?
    private var activeWindowPickerOverlay: WindowPickerOverlayCoordinator?
    private var activeCountdownOverlay: DelayedCaptureCountdownOverlay?
    private var cancelDelayedFlag: Bool = false

    /// Quick action chosen in the most recent area-capture confirmation toolbar, if any.
    private(set) var lastAreaQuickAction: AreaQuickAction?
    /// Optional callback invoked when the user clicks a quick action in the area-capture confirmation toolbar.
    var onAreaQuickAction: (@MainActor (AreaQuickAction) -> Void)?

    private(set) var lastCapturedRect: CGRect? {
        didSet {
            persistLastCapturedRect(lastCapturedRect)
        }
    }

    init(
        preferencesStore: PreferencesStore,
        backend: any ScreenCaptureBackend = LiveScreenCaptureBackend(),
        userDefaults: UserDefaults = .standard,
        presentInteractiveUI: Bool = true,
        delayedTickDuration: Duration = .seconds(1)
    ) {
        self.preferencesStore = preferencesStore
        self.backend = backend
        self.userDefaults = userDefaults
        self.presentInteractiveUI = presentInteractiveUI
        self.delayedTickDuration = delayedTickDuration
        self.lastCapturedRect = Self.loadLastCapturedRect(from: userDefaults)
    }

    // MARK: - Permissions & Enumeration

    func checkPermissions() async -> PermissionStatus {
        backend.checkPermissions()
    }

    func requestScreenRecordingPermission() async -> Bool {
        backend.requestScreenRecordingPermission()
    }

    func requestAccessibilityPermission(prompt: Bool) -> Bool {
        backend.requestAccessibilityPermission(prompt: prompt)
    }

    func availableDisplays() async throws -> [DisplayInfo] {
        try await backend.availableDisplays()
    }

    func availableWindows(excludingSelf: Bool) async throws -> [WindowInfo] {
        let displays = (try? await backend.availableDisplays()) ?? []
        let raw = try await backend.availableWindows(excludingSelf: excludingSelf)
        return WindowCandidateFilter.filter(
            raw,
            displays: displays,
            excludingSelf: excludingSelf,
            selfPID: ProcessInfo.processInfo.processIdentifier
        )
    }

    // MARK: - Fullscreen Capture

    func captureFullscreen(
        displayID: CGDirectDisplayID?,
        options: CaptureOptions
    ) async throws -> CaptureResult {
        cancelActiveOverlays()

        let displays = try await backend.availableDisplays()
        guard !displays.isEmpty else {
            throw JiestError.noDisplayAvailable
        }

        let targetDisplay: DisplayInfo
        if let requestedID = displayID {
            guard let matched = displays.first(where: { $0.displayID == requestedID }) else {
                throw JiestError.noDisplayAvailable
            }
            targetDisplay = matched
        } else {
            let mouseQuartz = backend.currentMouseLocationQuartz()
            targetDisplay = CaptureCoordinateConverter.displayContaining(
                quartzPoint: mouseQuartz,
                displays: displays
            ) ?? displays.first(where: \.isMain) ?? displays[0]
        }

        let (image, capturedDisplay) = try await backend.captureDisplay(
            displayID: targetDisplay.displayID,
            includeCursor: options.includeCursor,
            excludeSelfWindows: options.excludeSelfWindows,
            additionalExcludedWindowIDs: []
        )

        let metadata = CaptureMetadata(
            capturedAt: Date(),
            mode: .fullscreen,
            displayID: capturedDisplay.displayID,
            captureRect: capturedDisplay.frame,
            backingScaleFactor: capturedDisplay.backingScaleFactor,
            isScrollingCapture: false
        )
        return CaptureResult(
            image: image,
            scaleFactor: capturedDisplay.backingScaleFactor,
            metadata: metadata
        )
    }

    /// Captures all connected displays and composites them into a single combined image
    /// preserving their relative multi-monitor Quartz layout.
    func captureAllDisplaysCombined(
        options: CaptureOptions
    ) async throws -> CaptureResult {
        cancelActiveOverlays()

        let snapshots = try await backend.captureAllDisplays(
            includeCursor: options.includeCursor,
            excludeSelfWindows: options.excludeSelfWindows,
            additionalExcludedWindowIDs: []
        )
        guard !snapshots.isEmpty else {
            throw JiestError.noDisplayAvailable
        }

        if snapshots.count == 1, let only = snapshots.first {
            let scale = only.display.frame.width > 0
                ? max(1.0, CGFloat(only.image.width) / only.display.frame.width)
                : max(1.0, only.display.backingScaleFactor)
            let metadata = CaptureMetadata(
                capturedAt: Date(),
                mode: .fullscreen,
                displayID: only.display.displayID,
                captureRect: only.display.frame,
                backingScaleFactor: scale,
                isScrollingCapture: false
            )
            return CaptureResult(image: only.image, scaleFactor: scale, metadata: metadata)
        }

        var unionRect = snapshots[0].display.frame
        for snapshot in snapshots.dropFirst() {
            unionRect = unionRect.union(snapshot.display.frame)
        }

        guard let composited = CaptureCoordinateConverter.cropAndComposite(
            quartzRect: unionRect,
            from: snapshots
        ) else {
            throw JiestError.noDisplayAvailable
        }

        let metadata = CaptureMetadata(
            capturedAt: Date(),
            mode: .fullscreen,
            displayID: composited.primaryDisplay.displayID,
            captureRect: unionRect,
            backingScaleFactor: composited.scaleFactor,
            isScrollingCapture: false
        )
        return CaptureResult(
            image: composited.image,
            scaleFactor: composited.scaleFactor,
            metadata: metadata
        )
    }

    // MARK: - Area Capture (Advanced Frozen & Legacy Live)

    func captureArea(
        rect: CGRect?,
        options: CaptureOptions
    ) async throws -> CaptureResult {
        cancelActiveOverlays()

        // Direct programmatic rectangle capture
        if let providedRect = rect {
            let standardized = providedRect.standardized
            guard standardized.width > 0, standardized.height > 0 else {
                throw JiestError.invalidCaptureRect
            }

            let captured = try await backend.captureScreenRect(
                standardized,
                includeCursor: options.includeCursor,
                excludeSelfWindows: options.excludeSelfWindows,
                additionalExcludedWindowIDs: []
            )
            lastCapturedRect = standardized

            let metadata = CaptureMetadata(
                capturedAt: Date(),
                mode: .area,
                displayID: captured.displayID,
                captureRect: standardized,
                backingScaleFactor: captured.scaleFactor,
                isScrollingCapture: false
            )
            return CaptureResult(
                image: captured.image,
                scaleFactor: captured.scaleFactor,
                metadata: metadata
            )
        }

        // Interactive area capture
        guard backend.checkPermissions().screenRecordingGranted else {
            throw JiestError.screenRecordingPermissionDenied
        }
        guard presentInteractiveUI else {
            throw JiestError.captureCancelled
        }

        let displays = try await backend.availableDisplays()
        guard !displays.isEmpty else {
            throw JiestError.noDisplayAvailable
        }
        let allowWindowPick = (options.inlineWindowCapturePolicy != .disabled)
        let windows: [WindowInfo]
        if allowWindowPick {
            let rawWindows = (try? await backend.availableWindows(excludingSelf: options.excludeSelfWindows)) ?? []
            windows = WindowCandidateFilter.filter(
                rawWindows,
                displays: displays,
                excludingSelf: options.excludeSelfWindows,
                selfPID: ProcessInfo.processInfo.processIdentifier
            )
        } else {
            windows = []
        }

        // Advanced mode immediately freezes all displays before showing selection overlays
        let frozenSnapshots: [(display: DisplayInfo, image: CGImage)]
        if options.areaCaptureMode == .advanced {
            frozenSnapshots = try await backend.captureAllDisplays(
                includeCursor: options.includeCursor,
                excludeSelfWindows: options.excludeSelfWindows,
                additionalExcludedWindowIDs: []
            )
        } else {
            frozenSnapshots = []
        }

        let prefs = preferencesStore.preferences
        let overlay = AreaCaptureOverlayCoordinator(
            mode: options.areaCaptureMode,
            displays: displays,
            frozenSnapshots: frozenSnapshots,
            availableWindows: windows,
            primaryDisplayHeight: backend.primaryDisplayHeight(),
            initialMouseQuartz: backend.currentMouseLocationQuartz(),
            unit: prefs.measurementUnit,
            colorFormat: prefs.defaultColorFormat,
            allowWindowSwitch: allowWindowPick,
            confirmBeforeFinish: prefs.areaCaptureConfirmBeforeFinish,
            enableSmartElementDetection: prefs.enableSmartElementDetection
        )
        activeAreaOverlay = overlay
        lastAreaQuickAction = nil
        let outcome = await overlay.run()
        let bakedStrokes = overlay.overlayStrokes
        let bakedShape = overlay.selectionShape
        let bakedLasso = overlay.lassoQuartzPoints
        activeAreaOverlay = nil

        let selectedRect: CGRect
        switch outcome {
        case .cancelled:
            throw JiestError.captureCancelled

        case .window(let pickedWindow):
            try? await Task.sleep(for: .milliseconds(35))
            var windowOptions = options
            if options.inlineWindowCapturePolicy == .contentOnly {
                windowOptions.windowBackgroundStyle = .trimShadow
            }
            do {
                return try await captureAnyWindow(windowID: pickedWindow.windowID, options: windowOptions)
            } catch {
                let fallbackRect = pickedWindow.frame.standardized
                if options.areaCaptureMode == .advanced,
                   !frozenSnapshots.isEmpty,
                   fallbackRect.width >= 1,
                   fallbackRect.height >= 1,
                   let cropped = CaptureCoordinateConverter.cropAndComposite(
                    quartzRect: fallbackRect,
                    from: frozenSnapshots
                   ) {
                    let metadata = CaptureMetadata(
                        capturedAt: Date(),
                        mode: .anyWindow,
                        sourceAppName: pickedWindow.ownerName.isEmpty ? nil : pickedWindow.ownerName,
                        sourceBundleID: pickedWindow.bundleIdentifier,
                        sourceWindowTitle: pickedWindow.title.isEmpty ? nil : pickedWindow.title,
                        displayID: cropped.primaryDisplay.displayID,
                        captureRect: fallbackRect,
                        backingScaleFactor: cropped.scaleFactor,
                        isScrollingCapture: false
                    )
                    return CaptureResult(
                        image: cropped.image,
                        scaleFactor: cropped.scaleFactor,
                        metadata: metadata
                    )
                }
                throw error
            }

        case .windows(let pickedWindows):
            guard !pickedWindows.isEmpty else {
                throw JiestError.captureCancelled
            }
            try? await Task.sleep(for: .milliseconds(35))
            var windowOptions = options
            if options.inlineWindowCapturePolicy == .contentOnly {
                windowOptions.windowBackgroundStyle = .trimShadow
            }
            do {
                return try await captureWindows(
                    windowIDs: pickedWindows.map(\.windowID),
                    options: windowOptions
                )
            } catch {
                let unionRect = pickedWindows.dropFirst().reduce(pickedWindows[0].frame.standardized) { partial, win in
                    partial.union(win.frame.standardized)
                }
                if options.areaCaptureMode == .advanced,
                   !frozenSnapshots.isEmpty,
                   unionRect.width >= 1,
                   unionRect.height >= 1,
                   let cropped = CaptureCoordinateConverter.cropAndComposite(
                    quartzRect: unionRect,
                    from: frozenSnapshots
                   ) {
                    let appNames = pickedWindows
                        .map { $0.ownerName.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    var uniqueApps: [String] = []
                    for name in appNames where !uniqueApps.contains(name) {
                        uniqueApps.append(name)
                    }
                    let multiTitle = pickedWindows.count == 1
                        ? (pickedWindows[0].title.isEmpty ? nil : pickedWindows[0].title)
                        : String(format: L10n.tr("capture_hud.window_picker.multi_title"), pickedWindows.count)
                    let bundleIDs = Set(pickedWindows.compactMap(\.bundleIdentifier))
                    let metadata = CaptureMetadata(
                        capturedAt: Date(),
                        mode: .anyWindow,
                        sourceAppName: uniqueApps.isEmpty ? nil : uniqueApps.joined(separator: " + "),
                        sourceBundleID: bundleIDs.count == 1 ? bundleIDs.first : nil,
                        sourceWindowTitle: multiTitle,
                        displayID: cropped.primaryDisplay.displayID,
                        captureRect: unionRect,
                        backingScaleFactor: cropped.scaleFactor,
                        isScrollingCapture: false
                    )
                    return CaptureResult(
                        image: cropped.image,
                        scaleFactor: cropped.scaleFactor,
                        metadata: metadata
                    )
                }
                throw error
            }

        case .quickAction(let rect, let action):
            if action == .cancel {
                throw JiestError.captureCancelled
            }
            lastAreaQuickAction = action
            onAreaQuickAction?(action)
            selectedRect = rect

        case .rect(let rect):
            selectedRect = rect
        }

        do {
            let standardized = selectedRect.standardized
            guard standardized.width >= 1, standardized.height >= 1 else {
                throw JiestError.invalidCaptureRect
            }

            if options.areaCaptureMode == .advanced, !frozenSnapshots.isEmpty,
               let cropped = CaptureCoordinateConverter.cropAndComposite(
                quartzRect: standardized,
                from: frozenSnapshots
               ) {
                lastCapturedRect = standardized
                let metadata = CaptureMetadata(
                    capturedAt: Date(),
                    mode: .area,
                    displayID: cropped.primaryDisplay.displayID,
                    captureRect: standardized,
                    backingScaleFactor: cropped.scaleFactor,
                    isScrollingCapture: false
                )
                let baked = Self.bakeAreaMarkup(
                    image: cropped.image,
                    selection: standardized,
                    shape: bakedShape,
                    lassoQuartz: bakedLasso,
                    strokes: bakedStrokes
                )
                return CaptureResult(
                    image: baked,
                    scaleFactor: cropped.scaleFactor,
                    metadata: metadata
                )
            }

            // Legacy live capture (or fallback if frozen snapshot didn't cover rect):
            // Wait briefly for overlay windows to clear from the WindowServer compositor.
            try? await Task.sleep(for: .milliseconds(35))
            let captured = try await backend.captureScreenRect(
                standardized,
                includeCursor: options.includeCursor,
                excludeSelfWindows: options.excludeSelfWindows,
                additionalExcludedWindowIDs: []
            )
            lastCapturedRect = standardized
            let metadata = CaptureMetadata(
                capturedAt: Date(),
                mode: .area,
                displayID: captured.displayID,
                captureRect: standardized,
                backingScaleFactor: captured.scaleFactor,
                isScrollingCapture: false
            )
            let maskedImage = Self.bakeAreaMarkup(
                image: captured.image,
                selection: standardized,
                shape: bakedShape,
                lassoQuartz: bakedLasso,
                strokes: []
            )
            let overlayAnnotations = AreaMarkupCompositor.makeAnnotations(
                from: bakedStrokes,
                imagePixelSize: CGSize(width: maskedImage.width, height: maskedImage.height),
                selectionPointSize: standardized.size
            )
            return CaptureResult(
                image: maskedImage,
                scaleFactor: captured.scaleFactor,
                metadata: metadata,
                initialAnnotations: overlayAnnotations
            )
        }
    }

    private static func bakeAreaMarkup(
        image: CGImage,
        selection: CGRect,
        shape: AreaSelectionShape,
        lassoQuartz: [CGPoint],
        strokes: [AreaOverlayAnnotationStroke]
    ) -> CGImage {
        guard shape != .rectangle || !strokes.isEmpty else { return image }
        let local = lassoQuartz.map { CGPoint(x: $0.x - selection.minX, y: $0.y - selection.minY) }
        return AreaMarkupCompositor.apply(
            to: image,
            selectionPointSize: selection.size,
            shape: shape,
            lassoLocalPoints: local,
            strokes: strokes
        )
    }

    // MARK: - Repeat Last Area

    func repeatLastArea(options: CaptureOptions) async throws -> CaptureResult {
        if let rect = lastCapturedRect, rect.width > 0, rect.height > 0 {
            let displays = (try? await backend.availableDisplays()) ?? []
            let resolvedRect = Self.resolveRepeatAreaRect(rect, availableDisplays: displays)
            let result = try await captureArea(rect: resolvedRect, options: options)
            var updatedMeta = result.metadata
            updatedMeta.mode = .repeatArea
            return CaptureResult(
                id: result.id,
                image: result.image,
                scaleFactor: result.scaleFactor,
                metadata: updatedMeta
            )
        }

        // Graceful fallback to interactive area capture when no prior rect exists (SPEC §2.3).
        return try await captureArea(rect: nil, options: options)
    }

    /// Resolves a persisted repeat-area rectangle against currently connected displays.
    /// If the rect no longer intersects any connected display (e.g. external monitor unplugged),
    /// centers a size-clamped safe rectangle on the primary display.
    internal static func resolveRepeatAreaRect(
        _ rect: CGRect,
        availableDisplays displays: [DisplayInfo]
    ) -> CGRect {
        let standardized = rect.standardized
        guard !displays.isEmpty else { return standardized }

        let intersectsAnyDisplay = displays.contains { display in
            let intersection = standardized.intersection(display.frame)
            return !intersection.isNull && intersection.width >= 4 && intersection.height >= 4
        }
        if intersectsAnyDisplay {
            return standardized
        }

        let primary = displays.first(where: \.isMain) ?? displays[0]
        let insetX = min(24, primary.frame.width * 0.1)
        let insetY = min(48, primary.frame.height * 0.1)
        let safeFrame = primary.frame.insetBy(dx: insetX, dy: insetY)
        let targetBounds = (safeFrame.width >= 16 && safeFrame.height >= 16) ? safeFrame : primary.frame

        let clampedWidth = max(16, min(standardized.width, targetBounds.width))
        let clampedHeight = max(16, min(standardized.height, targetBounds.height))
        let originX = targetBounds.midX - clampedWidth / 2
        let originY = targetBounds.midY - clampedHeight / 2
        return CGRect(
            x: originX.rounded(),
            y: originY.rounded(),
            width: clampedWidth.rounded(),
            height: clampedHeight.rounded()
        )
    }

    // MARK: - Active Window & Any Window Capture

    func captureActiveWindow(options: CaptureOptions) async throws -> CaptureResult {
        cancelActiveOverlays()

        guard backend.checkPermissions().screenRecordingGranted else {
            throw JiestError.screenRecordingPermissionDenied
        }

        let displays = try await backend.availableDisplays()
        let rawWindows = try await backend.availableWindows(excludingSelf: options.excludeSelfWindows)
        let windows = WindowCandidateFilter.filter(
            rawWindows,
            displays: displays,
            excludingSelf: options.excludeSelfWindows,
            selfPID: ProcessInfo.processInfo.processIdentifier
        )
        guard !windows.isEmpty else {
            throw JiestError.noWindowAvailable
        }

        let frontPID = backend.frontmostApplicationPID()
        let mouseQuartz = backend.currentMouseLocationQuartz()
        let targetWindow = Self.selectActiveWindow(
            from: windows,
            displays: displays,
            frontmostPID: frontPID,
            mouseLocationQuartz: mouseQuartz
        )

        guard let resolvedWindow = targetWindow else {
            throw JiestError.noWindowAvailable
        }

        return try await performWindowCapture(
            windowID: resolvedWindow.windowID,
            mode: .activeWindow,
            options: options
        )
    }

    internal static func selectActiveWindow(
        from windows: [WindowInfo],
        displays: [DisplayInfo],
        frontmostPID: pid_t?,
        mouseLocationQuartz: CGPoint
    ) -> WindowInfo? {
        guard !windows.isEmpty else {
            return nil
        }

        let candidates: [WindowInfo]
        if let frontmostPID {
            let frontmostNormal = windows.filter { $0.ownerPID == frontmostPID && $0.layer == 0 }
            if !frontmostNormal.isEmpty {
                candidates = frontmostNormal
            } else {
                let normalWindows = windows.filter { $0.layer == 0 }
                guard !normalWindows.isEmpty else {
                    return windows.first
                }
                candidates = normalWindows
            }
        } else {
            let normalWindows = windows.filter { $0.layer == 0 }
            guard !normalWindows.isEmpty else {
                return windows.first
            }
            candidates = normalWindows
        }

        guard candidates.count > 1, !displays.isEmpty else {
            return candidates.first
        }

        let activeDisplay = CaptureCoordinateConverter.displayContaining(
            quartzPoint: mouseLocationQuartz,
            displays: displays
        )

        func isSuspiciousOversizedUntitledContainer(_ win: WindowInfo) -> Bool {
            guard win.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return false
            }

            if let bestDisplay = CaptureCoordinateConverter.displayIntersectingMost(
                quartzRect: win.frame,
                displays: displays
            ), win.frame.width > bestDisplay.frame.width * 1.05
                || win.frame.height > bestDisplay.frame.height * 1.05 {
                return true
            }

            var heavilyCoveredDisplays = 0
            for display in displays {
                let displayArea = display.frame.width * display.frame.height
                guard displayArea > 0 else { continue }
                let intersection = win.frame.intersection(display.frame)
                guard !intersection.isNull, !intersection.isEmpty else { continue }
                if intersection.width * intersection.height >= displayArea * 0.5 {
                    heavilyCoveredDisplays += 1
                    if heavilyCoveredDisplays >= 2 {
                        return true
                    }
                }
            }

            return false
        }

        func isOnActiveDisplay(_ win: WindowInfo) -> Bool {
            guard let activeDisplay else {
                return false
            }
            let center = CGPoint(x: win.frame.midX, y: win.frame.midY)
            if activeDisplay.frame.contains(center) {
                return true
            }
            return CaptureCoordinateConverter.displayIntersectingMost(
                quartzRect: win.frame,
                displays: displays
            )?.displayID == activeDisplay.displayID
        }

        func isFullscreenOnActiveDisplay(_ win: WindowInfo) -> Bool {
            guard let activeDisplay else {
                return false
            }
            return WindowCaptureGeometryResolver.isFullscreenWindow(
                windowFrame: win.frame,
                owningDisplayFrame: activeDisplay.frame
            )
        }

        let nonSuspicious = candidates.filter { !isSuspiciousOversizedUntitledContainer($0) }
        let pool = nonSuspicious.isEmpty ? candidates : nonSuspicious

        guard pool.count > 1 else {
            return pool.first
        }

        struct RankedCandidate {
            let window: WindowInfo
            let onActiveDisplay: Bool
            let isSubstantive: Bool
            let zOrderIndex: Int
        }

        let ranked = pool.enumerated().map { index, window in
            let hasTitle = !window.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return RankedCandidate(
                window: window,
                onActiveDisplay: isOnActiveDisplay(window),
                isSubstantive: hasTitle || isFullscreenOnActiveDisplay(window),
                zOrderIndex: index
            )
        }

        return ranked.min { lhs, rhs in
            if lhs.onActiveDisplay != rhs.onActiveDisplay {
                return lhs.onActiveDisplay
            }
            if lhs.isSubstantive != rhs.isSubstantive {
                return lhs.isSubstantive
            }
            return lhs.zOrderIndex < rhs.zOrderIndex
        }?.window
    }

    func pickWindow(options: CaptureOptions) async throws -> WindowInfo {
        cancelActiveOverlays()
        guard backend.checkPermissions().screenRecordingGranted else {
            throw JiestError.screenRecordingPermissionDenied
        }
        let displays = try await backend.availableDisplays()
        let rawWindows = try await backend.availableWindows(excludingSelf: options.excludeSelfWindows)
        let windows = WindowCandidateFilter.filter(
            rawWindows,
            displays: displays,
            excludingSelf: options.excludeSelfWindows,
            selfPID: ProcessInfo.processInfo.processIdentifier
        )
        guard !windows.isEmpty else { throw JiestError.noWindowAvailable }
        let picker = WindowPickerOverlayCoordinator(
            displays: displays,
            windows: windows,
            primaryDisplayHeight: backend.primaryDisplayHeight(),
            initialMouseQuartz: backend.currentMouseLocationQuartz(),
            allowMultiSelect: false
        )
        activeWindowPickerOverlay = picker
        let picked = await picker.run()
        activeWindowPickerOverlay = nil
        guard let picked else { throw JiestError.captureCancelled }
        return picked
    }

    func captureAnyWindow(
        windowID: CGWindowID?,
        options: CaptureOptions
    ) async throws -> CaptureResult {
        cancelActiveOverlays()

        guard backend.checkPermissions().screenRecordingGranted else {
            throw JiestError.screenRecordingPermissionDenied
        }

        if let windowID {
            return try await performWindowCapture(
                windowID: windowID,
                mode: .anyWindow,
                options: options
            )
        }

        guard presentInteractiveUI else {
            throw JiestError.captureCancelled
        }
        let displays = try await backend.availableDisplays()
        guard !displays.isEmpty else {
            throw JiestError.noDisplayAvailable
        }
        let rawWindows = try await backend.availableWindows(excludingSelf: options.excludeSelfWindows)
        let windows = WindowCandidateFilter.filter(
            rawWindows,
            displays: displays,
            excludingSelf: options.excludeSelfWindows,
            selfPID: ProcessInfo.processInfo.processIdentifier
        )
        guard !windows.isEmpty else {
            throw JiestError.noWindowAvailable
        }

        let picker = WindowPickerOverlayCoordinator(
            displays: displays,
            windows: windows,
            primaryDisplayHeight: backend.primaryDisplayHeight(),
            initialMouseQuartz: backend.currentMouseLocationQuartz(),
            allowMultiSelect: true
        )
        activeWindowPickerOverlay = picker
        let pickedWindows = await picker.runMultiSelect()
        activeWindowPickerOverlay = nil

        guard !pickedWindows.isEmpty else {
            throw JiestError.captureCancelled
        }
        try? await Task.sleep(for: .milliseconds(35))

        if pickedWindows.count == 1 {
            return try await performWindowCapture(
                windowID: pickedWindows[0].windowID,
                mode: .anyWindow,
                options: options
            )
        }

        return try await performMultiWindowCapture(
            windowIDs: pickedWindows.map(\.windowID),
            mode: .anyWindow,
            options: options
        )
    }

    /// Programmatically captures and composites one or more windows in their original screen layout.
    internal func captureWindows(
        windowIDs: [CGWindowID],
        options: CaptureOptions
    ) async throws -> CaptureResult {
        cancelActiveOverlays()
        guard backend.checkPermissions().screenRecordingGranted else {
            throw JiestError.screenRecordingPermissionDenied
        }
        guard !windowIDs.isEmpty else {
            throw JiestError.noWindowAvailable
        }
        if windowIDs.count == 1 {
            return try await performWindowCapture(
                windowID: windowIDs[0],
                mode: .anyWindow,
                options: options
            )
        }
        return try await performMultiWindowCapture(
            windowIDs: windowIDs,
            mode: .anyWindow,
            options: options
        )
    }

    private func performMultiWindowCapture(
        windowIDs: [CGWindowID],
        mode: CaptureMode,
        options: CaptureOptions
    ) async throws -> CaptureResult {
        var uniqueIDs: [CGWindowID] = []
        uniqueIDs.reserveCapacity(windowIDs.count)
        var seen = Set<CGWindowID>()
        for id in windowIDs where seen.insert(id).inserted {
            uniqueIDs.append(id)
        }
        guard !uniqueIDs.isEmpty else {
            throw JiestError.noWindowAvailable
        }
        if uniqueIDs.count == 1 {
            return try await performWindowCapture(
                windowID: uniqueIDs[0],
                mode: mode,
                options: options
            )
        }

        let orderedWindows = (try? await backend.availableWindows(excludingSelf: options.excludeSelfWindows)) ?? []
        var zOrderLookup: [CGWindowID: Int] = [:]
        zOrderLookup.reserveCapacity(orderedWindows.count)
        for (idx, win) in orderedWindows.enumerated() {
            zOrderLookup[win.windowID] = idx
        }

        let trimShadow: Bool
        if case .trimShadow = options.windowBackgroundStyle {
            trimShadow = true
        } else {
            trimShadow = false
        }

        var slices: [CapturedWindowSlice] = []
        slices.reserveCapacity(uniqueIDs.count)
        var lastError: Error?

        for (selectionIndex, id) in uniqueIDs.enumerated() {
            do {
                let raw = try await backend.captureRawWindow(
                    windowID: id,
                    trimShadow: trimShadow,
                    includeCursor: options.includeCursor
                )
                let zIndex = zOrderLookup[id] ?? (orderedWindows.count + selectionIndex)
                slices.append(
                    CapturedWindowSlice(
                        windowInfo: raw.windowInfo,
                        image: raw.image,
                        scaleFactor: raw.scaleFactor,
                        displayID: raw.displayID,
                        zOrderIndex: zIndex
                    )
                )
            } catch {
                lastError = error
            }
        }

        guard !slices.isEmpty else {
            throw lastError ?? JiestError.noWindowAvailable
        }

        if slices.count == 1 {
            return try await performWindowCapture(
                windowID: slices[0].windowInfo.windowID,
                mode: mode,
                options: options
            )
        }

        let needsBackdropPadding: Bool = {
            switch options.windowBackgroundStyle {
            case .wallpaper, .solidColor:
                return true
            case .transparent, .trimShadow:
                return false
            }
        }()
        let extraPaddingPoints: CGFloat = needsBackdropPadding
            ? WindowBackgroundCompositor.defaultSolidBackdropPaddingPoints
            : 0

        var wallpaperImage: CGImage?
        if case .wallpaper = options.windowBackgroundStyle {
            var unionRect = slices[0].windowInfo.frame.standardized
            for slice in slices.dropFirst() {
                unionRect = unionRect.union(slice.windowInfo.frame.standardized)
            }
            let paddedRect = unionRect.insetBy(dx: -extraPaddingPoints, dy: -extraPaddingPoints)
            let maxScale = slices.map(\.scaleFactor).max() ?? 2.0
            wallpaperImage = await backend.captureWallpaperRegion(
                quartzRect: paddedRect,
                scaleFactor: maxScale
            )
        }

        guard let composited = MultiWindowCompositor.composite(
            slices: slices,
            style: options.windowBackgroundStyle,
            wallpaperImage: wallpaperImage,
            extraPaddingPoints: extraPaddingPoints
        ) else {
            throw JiestError.captureFailed(L10n.tr("error.capture_multi_window_composite_failed"))
        }

        var appNames: [String] = []
        var seenApps = Set<String>()
        for slice in slices {
            let trimmed = slice.windowInfo.ownerName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, seenApps.insert(trimmed).inserted {
                appNames.append(trimmed)
            }
        }
        let combinedAppName: String? = appNames.isEmpty ? nil : appNames.joined(separator: " + ")

        let bundleIDs = Set(slices.compactMap(\.windowInfo.bundleIdentifier))
        let sharedBundleID: String? = bundleIDs.count == 1 ? bundleIDs.first : nil
        let multiTitle = String(format: L10n.tr("capture_hud.window_picker.multi_title"), slices.count)

        let metadata = CaptureMetadata(
            capturedAt: Date(),
            mode: mode,
            sourceAppName: combinedAppName,
            sourceBundleID: sharedBundleID,
            sourceWindowTitle: multiTitle,
            displayID: composited.primaryDisplayID,
            captureRect: composited.unionWindowFrame,
            backingScaleFactor: composited.scaleFactor,
            isScrollingCapture: false
        )

        return CaptureResult(
            image: composited.image,
            scaleFactor: composited.scaleFactor,
            metadata: metadata
        )
    }

    private func performWindowCapture(
        windowID: CGWindowID,
        mode: CaptureMode,
        options: CaptureOptions
    ) async throws -> CaptureResult {
        let captured = try await backend.captureWindow(
            windowID: windowID,
            style: options.windowBackgroundStyle,
            includeCursor: options.includeCursor
        )

        let metadata = CaptureMetadata(
            capturedAt: Date(),
            mode: mode,
            sourceAppName: captured.windowInfo.ownerName.isEmpty ? nil : captured.windowInfo.ownerName,
            sourceBundleID: captured.windowInfo.bundleIdentifier,
            sourceWindowTitle: captured.windowInfo.title.isEmpty ? nil : captured.windowInfo.title,
            displayID: captured.displayID,
            captureRect: captured.windowInfo.frame,
            backingScaleFactor: captured.scaleFactor,
            isScrollingCapture: false
        )

        return CaptureResult(
            image: captured.image,
            scaleFactor: captured.scaleFactor,
            metadata: metadata
        )
    }

    // MARK: - Delayed Capture

    func captureDelayed(
        seconds: Int,
        target: DelayedCaptureTarget,
        options: CaptureOptions,
        onTick: (@Sendable (Int) -> Void)?
    ) async throws -> CaptureResult {
        cancelActiveOverlays()

        let clampedSeconds = max(1, min(60, seconds))
        cancelDelayedFlag = false

        var countdownOverlay: DelayedCaptureCountdownOverlay?
        if presentInteractiveUI {
            let displays = (try? await backend.availableDisplays()) ?? []
            let mouseQuartz = backend.currentMouseLocationQuartz()
            let activeDisplay = CaptureCoordinateConverter.displayContaining(
                quartzPoint: mouseQuartz,
                displays: displays
            ) ?? displays.first
            let displayFrame = activeDisplay?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)

            let overlay = DelayedCaptureCountdownOverlay(
                totalSeconds: clampedSeconds,
                displayFrameQuartz: displayFrame,
                primaryDisplayHeight: backend.primaryDisplayHeight()
            ) { [weak self] in
                self?.cancelDelayedFlag = true
            }
            activeCountdownOverlay = overlay
            countdownOverlay = overlay
            overlay.show(remainingSeconds: clampedSeconds)
        }

        defer {
            countdownOverlay?.dismiss()
            if activeCountdownOverlay === countdownOverlay {
                activeCountdownOverlay = nil
            }
        }

        for remaining in stride(from: clampedSeconds, through: 1, by: -1) {
            if cancelDelayedFlag || Task.isCancelled {
                throw JiestError.captureCancelled
            }
            countdownOverlay?.update(remainingSeconds: remaining)
            onTick?(remaining)

            try await sleepCancellably(duration: delayedTickDuration)
        }

        if cancelDelayedFlag || Task.isCancelled {
            throw JiestError.captureCancelled
        }

        countdownOverlay?.dismiss()
        activeCountdownOverlay = nil
        onTick?(0)

        if presentInteractiveUI {
            try? await Task.sleep(for: .milliseconds(30))
        }

        let baseResult: CaptureResult
        switch target {
        case .fullscreen:
            baseResult = try await captureFullscreen(displayID: nil, options: options)
        case .area:
            baseResult = try await captureArea(rect: nil, options: options)
        case .activeWindow:
            baseResult = try await captureActiveWindow(options: options)
        case .anyWindow:
            baseResult = try await captureAnyWindow(windowID: nil, options: options)
        }

        var metadata = baseResult.metadata
        metadata.mode = .delayed(seconds: clampedSeconds, target: target)
        return CaptureResult(
            id: baseResult.id,
            image: baseResult.image,
            scaleFactor: baseResult.scaleFactor,
            metadata: metadata
        )
    }

    // MARK: - Helpers

    private func sleepCancellably(duration: Duration) async throws {
        let components = duration.components
        let totalNanos = Double(components.seconds) * 1_000_000_000.0 + Double(components.attoseconds) / 1_000_000_000.0
        let totalMillis = max(1, Int((totalNanos / 1_000_000.0).rounded()))
        let sliceMillis = min(40, totalMillis)
        var elapsed = 0

        while elapsed < totalMillis {
            if cancelDelayedFlag || Task.isCancelled {
                throw JiestError.captureCancelled
            }
            let step = min(sliceMillis, totalMillis - elapsed)
            do {
                try await Task.sleep(for: .milliseconds(step))
            } catch {
                throw JiestError.captureCancelled
            }
            elapsed += step
        }
    }

    private func cancelActiveOverlays() {
        activeAreaOverlay?.cancel()
        activeAreaOverlay = nil
        activeWindowPickerOverlay?.cancel()
        activeWindowPickerOverlay = nil
        cancelDelayedFlag = true
        activeCountdownOverlay?.dismiss()
        activeCountdownOverlay = nil
    }

    private func persistLastCapturedRect(_ rect: CGRect?) {
        guard let rect else {
            userDefaults.removeObject(forKey: Self.lastCapturedRectStorageKey)
            return
        }
        let encoded = [rect.origin.x, rect.origin.y, rect.size.width, rect.size.height].map(Double.init)
        userDefaults.set(encoded, forKey: Self.lastCapturedRectStorageKey)
    }

    private static func loadLastCapturedRect(from defaults: UserDefaults) -> CGRect? {
        guard let arr = defaults.array(forKey: lastCapturedRectStorageKey) as? [Double],
              arr.count == 4 else {
            return nil
        }
        let rect = CGRect(x: arr[0], y: arr[1], width: arr[2], height: arr[3]).standardized
        return (rect.width > 0 && rect.height > 0) ? rect : nil
    }
}
