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
        let rawWindows = (try? await backend.availableWindows(excludingSelf: options.excludeSelfWindows)) ?? []
        let windows = WindowCandidateFilter.filter(
            rawWindows,
            displays: displays,
            excludingSelf: options.excludeSelfWindows,
            selfPID: ProcessInfo.processInfo.processIdentifier
        )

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
            allowWindowSwitch: true
        )
        activeAreaOverlay = overlay
        let outcome = await overlay.run()
        activeAreaOverlay = nil

        switch outcome {
        case .cancelled:
            throw JiestError.captureCancelled

        case .window(let pickedWindow):
            if options.areaCaptureMode == .legacy {
                try? await Task.sleep(for: .milliseconds(35))
            }
            return try await captureAnyWindow(windowID: pickedWindow.windowID, options: options)

        case .rect(let selectedRect):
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
                return CaptureResult(
                    image: cropped.image,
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
            return CaptureResult(
                image: captured.image,
                scaleFactor: captured.scaleFactor,
                metadata: metadata
            )
        }
    }

    // MARK: - Repeat Last Area

    func repeatLastArea(options: CaptureOptions) async throws -> CaptureResult {
        if let rect = lastCapturedRect, rect.width > 0, rect.height > 0 {
            let result = try await captureArea(rect: rect, options: options)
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

    // MARK: - Active Window & Any Window Capture

    func captureActiveWindow(options: CaptureOptions) async throws -> CaptureResult {
        cancelActiveOverlays()

        guard backend.checkPermissions().screenRecordingGranted else {
            throw JiestError.screenRecordingPermissionDenied
        }

        let displays = (try? await backend.availableDisplays()) ?? []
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

        // Prefer the topmost normal-layer window of the current frontmost non-Jiest application.
        let targetWindow: WindowInfo?
        if let frontPID = backend.frontmostApplicationPID(),
           let frontMatch = windows.first(where: { $0.ownerPID == frontPID && $0.layer == 0 }) {
            targetWindow = frontMatch
        } else if let topNormal = windows.first(where: { $0.layer == 0 }) {
            targetWindow = topNormal
        } else {
            targetWindow = windows.first
        }

        guard let resolvedWindow = targetWindow else {
            throw JiestError.noWindowAvailable
        }

        return try await performWindowCapture(
            windowID: resolvedWindow.windowID,
            mode: .activeWindow,
            options: options
        )
    }

    func captureAnyWindow(
        windowID: CGWindowID?,
        options: CaptureOptions
    ) async throws -> CaptureResult {
        cancelActiveOverlays()

        guard backend.checkPermissions().screenRecordingGranted else {
            throw JiestError.screenRecordingPermissionDenied
        }

        let resolvedWindowID: CGWindowID
        if let windowID {
            resolvedWindowID = windowID
        } else {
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
                initialMouseQuartz: backend.currentMouseLocationQuartz()
            )
            activeWindowPickerOverlay = picker
            let picked = await picker.run()
            activeWindowPickerOverlay = nil

            guard let picked else {
                throw JiestError.captureCancelled
            }
            try? await Task.sleep(for: .milliseconds(35))
            resolvedWindowID = picked.windowID
        }

        return try await performWindowCapture(
            windowID: resolvedWindowID,
            mode: .anyWindow,
            options: options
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
