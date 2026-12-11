import AppKit
import CoreGraphics
import Foundation

/// Production `@MainActor` implementation of `ScrollingCaptureServicing` (SPEC §2.6).
/// Supports downward and upward (reverse) scrolling, Auto mode (`CGEvent` scroll wheel ticks at
/// `options.scrollingSpeedLevel` 0...3 with automatic bottom/top unchanged detection and
/// `scrollingMaxHeight` clamping) AND Manual mode (continuous frame stitching while user scrolls).
@MainActor
internal final class ScrollingCaptureService: ScrollingCaptureServicing {
    private let preferencesStore: PreferencesStore
    private let backend: any ScreenCaptureBackend
    private let presentInteractiveUI: Bool
    private let autoStepIntervalOverride: TimeInterval?
    private let manualPollIntervalSeconds: TimeInterval

    private(set) var isCapturing: Bool = false

    private var finishRequested: Bool = false
    private var cancelRequested: Bool = false
    private var activeSelectionOverlay: AreaCaptureOverlayCoordinator?
    private var activeHUD: ScrollingCaptureHUDOverlay?

    init(
        preferencesStore: PreferencesStore,
        backend: any ScreenCaptureBackend = LiveScreenCaptureBackend(),
        presentInteractiveUI: Bool = true,
        autoStepIntervalOverride: TimeInterval? = nil,
        manualPollIntervalSeconds: TimeInterval = 0.12
    ) {
        self.preferencesStore = preferencesStore
        self.backend = backend
        self.presentInteractiveUI = presentInteractiveUI
        self.autoStepIntervalOverride = autoStepIntervalOverride
        self.manualPollIntervalSeconds = max(0.005, manualPollIntervalSeconds)
    }

    func startScrollingCapture(
        direction: ScrollDirection,
        in rect: CGRect?,
        options: CaptureOptions,
        onStateChange: @escaping @Sendable (ScrollingCaptureState) -> Void
    ) async throws -> CaptureResult {
        // Guard against overlapping runs cleanly.
        if isCapturing {
            cancelScrollingCapture()
        }

        let permissions = backend.checkPermissions()
        guard permissions.screenRecordingGranted else {
            onStateChange(.failed(JiestError.screenRecordingPermissionDenied.localizedDescription))
            throw JiestError.screenRecordingPermissionDenied
        }

        if !options.manualScrollingMode && !permissions.accessibilityGranted {
            onStateChange(.failed(JiestError.accessibilityPermissionDenied.localizedDescription))
            throw JiestError.accessibilityPermissionDenied
        }

        // Step 1: Resolve scrollable target region (interactive selection if `rect == nil`).
        let targetRect: CGRect
        if let providedRect = rect {
            let standardized = providedRect.standardized
            guard standardized.width >= 8, standardized.height >= 8 else {
                onStateChange(.failed(JiestError.invalidCaptureRect.localizedDescription))
                throw JiestError.invalidCaptureRect
            }
            targetRect = standardized
        } else {
            guard presentInteractiveUI else {
                onStateChange(.cancelled)
                throw JiestError.captureCancelled
            }
            onStateChange(.selectingArea)
            let displays = try await backend.availableDisplays()
            guard !displays.isEmpty else {
                onStateChange(.failed(JiestError.noDisplayAvailable.localizedDescription))
                throw JiestError.noDisplayAvailable
            }

            let prefs = preferencesStore.preferences
            let selector = AreaCaptureOverlayCoordinator(
                mode: .legacy,
                displays: displays,
                frozenSnapshots: [],
                availableWindows: [],
                primaryDisplayHeight: backend.primaryDisplayHeight(),
                initialMouseQuartz: backend.currentMouseLocationQuartz(),
                unit: prefs.measurementUnit,
                colorFormat: prefs.defaultColorFormat,
                allowWindowSwitch: false
            )
            activeSelectionOverlay = selector
            let outcome = await selector.run()
            activeSelectionOverlay = nil

            switch outcome {
            case .rect(let selectedRect):
                let standardized = selectedRect.standardized
                guard standardized.width >= 8, standardized.height >= 8 else {
                    onStateChange(.failed(JiestError.invalidCaptureRect.localizedDescription))
                    throw JiestError.invalidCaptureRect
                }
                targetRect = standardized
                try? await Task.sleep(for: .milliseconds(35))
            case .window(let win):
                targetRect = win.frame.standardized
                try? await Task.sleep(for: .milliseconds(35))
            case .cancelled:
                onStateChange(.cancelled)
                throw JiestError.captureCancelled
            }
        }

        isCapturing = true
        finishRequested = false
        cancelRequested = false

        var excludedWindowIDs: Set<CGWindowID> = []
        var hudOverlay: ScrollingCaptureHUDOverlay?

        if presentInteractiveUI {
            let displays = (try? await backend.availableDisplays()) ?? []
            let owningDisplay = CaptureCoordinateConverter.displayIntersectingMost(
                quartzRect: targetRect,
                displays: displays
            ) ?? displays.first
            let displayFrame = owningDisplay?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)

            let hud = ScrollingCaptureHUDOverlay(
                targetRectQuartz: targetRect,
                displayFrameQuartz: displayFrame,
                primaryDisplayHeight: backend.primaryDisplayHeight(),
                direction: direction,
                isManual: options.manualScrollingMode,
                maxHeight: options.scrollingMaxHeight,
                onStopOrDone: { [weak self] in
                    self?.finishScrollingCapture()
                },
                onCancel: { [weak self] in
                    self?.cancelScrollingCapture()
                }
            )
            activeHUD = hud
            hudOverlay = hud
            hud.show()
            excludedWindowIDs.insert(hud.windowID)
        }

        defer {
            hudOverlay?.dismiss()
            if activeHUD === hudOverlay {
                activeHUD = nil
            }
            isCapturing = false
        }

        // Step 2: Capture initial frame and initialize stitcher.
        let initialCapture = try await backend.captureScreenRect(
            targetRect,
            includeCursor: false,
            excludeSelfWindows: options.excludeSelfWindows,
            additionalExcludedWindowIDs: excludedWindowIDs
        )

        var stitcher = ScrollingImageStitcher(
            direction: direction,
            maxHeight: options.scrollingMaxHeight
        )
        let initOutcome = stitcher.append(frame: initialCapture.image)
        hudOverlay?.update(
            widthPixels: stitcher.width,
            heightPixels: stitcher.currentHeight,
            frameCount: stitcher.frameCount,
            maxHeight: options.scrollingMaxHeight
        )
        onStateChange(
            .capturing(
                frameCount: stitcher.frameCount,
                stitchedPixelHeight: stitcher.currentHeight,
                maxHeight: options.scrollingMaxHeight,
                isManual: options.manualScrollingMode
            )
        )

        if case .reachedMaxHeight = initOutcome {
            finishRequested = true
        }

        // Step 3: Auto or Manual frame acquisition + live stitching loop.
        let scrollCenter = CGPoint(x: targetRect.midX, y: targetRect.midY)
        let autoInterval = autoStepIntervalOverride ?? options.scrollingStepIntervalSeconds

        var consecutiveUnchanged = 0
        var consecutiveNoOverlap = 0
        let maxAutoSteps = 400

        var stepCounter = 0
        while !finishRequested && !cancelRequested && !Task.isCancelled {
            if options.manualScrollingMode {
                try await sleepResponsive(seconds: manualPollIntervalSeconds)
                if finishRequested || cancelRequested || Task.isCancelled { break }

                let nextCapture = try await backend.captureScreenRect(
                    targetRect,
                    includeCursor: false,
                    excludeSelfWindows: options.excludeSelfWindows,
                    additionalExcludedWindowIDs: excludedWindowIDs
                )
                let outcome = stitcher.append(frame: nextCapture.image)
                switch outcome {
                case .stitched(_, let totalHeight):
                    hudOverlay?.update(
                        widthPixels: stitcher.width,
                        heightPixels: totalHeight,
                        frameCount: stitcher.frameCount,
                        maxHeight: options.scrollingMaxHeight
                    )
                    onStateChange(
                        .capturing(
                            frameCount: stitcher.frameCount,
                            stitchedPixelHeight: totalHeight,
                            maxHeight: options.scrollingMaxHeight,
                            isManual: true
                        )
                    )
                case .reachedMaxHeight(let totalHeight):
                    hudOverlay?.update(
                        widthPixels: stitcher.width,
                        heightPixels: totalHeight,
                        frameCount: stitcher.frameCount,
                        maxHeight: options.scrollingMaxHeight
                    )
                    onStateChange(
                        .capturing(
                            frameCount: stitcher.frameCount,
                            stitchedPixelHeight: totalHeight,
                            maxHeight: options.scrollingMaxHeight,
                            isManual: true
                        )
                    )
                    finishRequested = true
                case .unchanged, .noOverlapFound, .initialized:
                    break
                }
            } else {
                // Auto mode: synthesize scroll wheel ticks and wait for scroll settle.
                stepCounter += 1
                if stepCounter > maxAutoSteps {
                    break
                }

                let stepDelta = computeScrollWheelDeltaPixels(
                    viewportHeightPoints: targetRect.height,
                    direction: direction,
                    reverseScrollDirection: options.scrollingReverseDirection,
                    scrollableBodyRatio: stitcher.effectiveScrollableBodyRatio,
                    isInitialStep: stitcher.frameCount <= 1
                )
                let firstHalf = stepDelta / 2
                let secondHalf = stepDelta - firstHalf
                _ = backend.postScrollWheelEvent(at: scrollCenter, deltaPixelsY: firstHalf)
                if autoInterval >= 0.05 {
                    try await sleepResponsive(seconds: min(0.03, autoInterval * 0.2))
                }
                if finishRequested || cancelRequested || Task.isCancelled { break }
                _ = backend.postScrollWheelEvent(at: scrollCenter, deltaPixelsY: secondHalf)

                try await sleepResponsive(seconds: autoInterval)
                if finishRequested || cancelRequested || Task.isCancelled { break }

                let nextCapture = try await backend.captureScreenRect(
                    targetRect,
                    includeCursor: false,
                    excludeSelfWindows: options.excludeSelfWindows,
                    additionalExcludedWindowIDs: excludedWindowIDs
                )

                let outcome = stitcher.append(frame: nextCapture.image)
                switch outcome {
                case .stitched(_, let totalHeight):
                    consecutiveUnchanged = 0
                    consecutiveNoOverlap = 0
                    hudOverlay?.update(
                        widthPixels: stitcher.width,
                        heightPixels: totalHeight,
                        frameCount: stitcher.frameCount,
                        maxHeight: options.scrollingMaxHeight
                    )
                    onStateChange(
                        .capturing(
                            frameCount: stitcher.frameCount,
                            stitchedPixelHeight: totalHeight,
                            maxHeight: options.scrollingMaxHeight,
                            isManual: false
                        )
                    )

                case .unchanged:
                    consecutiveUnchanged += 1
                    // SPEC §2.6: stop automatically when two consecutive scroll steps produce zero visual change.
                    if consecutiveUnchanged >= 2 {
                        finishRequested = true
                    }

                case .noOverlapFound:
                    consecutiveNoOverlap += 1
                    if consecutiveNoOverlap >= 3 {
                        finishRequested = true
                    }

                case .reachedMaxHeight(let totalHeight):
                    hudOverlay?.update(
                        widthPixels: stitcher.width,
                        heightPixels: totalHeight,
                        frameCount: stitcher.frameCount,
                        maxHeight: options.scrollingMaxHeight
                    )
                    onStateChange(
                        .capturing(
                            frameCount: stitcher.frameCount,
                            stitchedPixelHeight: totalHeight,
                            maxHeight: options.scrollingMaxHeight,
                            isManual: false
                        )
                    )
                    finishRequested = true

                case .initialized:
                    break
                }
            }
        }

        if cancelRequested || Task.isCancelled {
            onStateChange(.cancelled)
            throw JiestError.captureCancelled
        }

        // Step 4: Assemble final stitched image.
        onStateChange(.stitching)
        guard let stitchedImage = stitcher.buildStitchedImage() else {
            let err = JiestError.scrollingCaptureFailed(L10n.tr("error.scrolling_stitch_failed"))
            onStateChange(.failed(err.localizedDescription))
            throw err
        }

        onStateChange(.completed)
        let metadata = CaptureMetadata(
            capturedAt: Date(),
            mode: direction == .down ? .scrollingDown : .scrollingUp,
            displayID: initialCapture.displayID,
            captureRect: targetRect,
            backingScaleFactor: initialCapture.scaleFactor,
            isScrollingCapture: true
        )
        return CaptureResult(
            image: stitchedImage,
            scaleFactor: initialCapture.scaleFactor,
            metadata: metadata
        )
    }

    func finishScrollingCapture() {
        finishRequested = true
    }

    func cancelScrollingCapture() {
        cancelRequested = true
        activeSelectionOverlay?.cancel()
        activeSelectionOverlay = nil
    }

    // MARK: - Helpers

    /// Computes vertical pixel delta for `CGEvent(scrollWheelEvent2Source:units:.pixel)`.
    /// Uses a conservative initial step before sticky bar thickness is known and then adapts to the
    /// inner scrollable body height so thick sticky headers/footers always retain generous overlap.
    internal func computeScrollWheelDeltaPixels(
        viewportHeightPoints: CGFloat,
        direction: ScrollDirection,
        reverseScrollDirection: Bool,
        scrollableBodyRatio: CGFloat = 1.0,
        isInitialStep: Bool = false
    ) -> Int32 {
        let clampedRatio = min(1.0, max(0.2, scrollableBodyRatio))
        let effectiveViewport = viewportHeightPoints * clampedRatio
        let fraction: CGFloat = isInitialStep ? 0.32 : (clampedRatio < 0.95 ? 0.42 : 0.45)
        let minStep: CGFloat = clampedRatio < 0.95 ? 40 : (isInitialStep ? 56 : 100)
        let magnitude = Int32(min(420, max(minStep, (effectiveViewport * fraction).rounded())))
        // Standard macOS pixel wheel: negative delta scrolls content down (reveals lower rows),
        // positive delta scrolls content up (reveals higher rows).
        var sign: Int32 = (direction == .down) ? -1 : 1
        if reverseScrollDirection {
            sign = -sign
        }
        return magnitude * sign
    }

    private func sleepResponsive(seconds: TimeInterval) async throws {
        let totalMillis = max(1, Int((seconds * 1000.0).rounded()))
        let chunkMillis = min(35, totalMillis)
        var elapsed = 0
        while elapsed < totalMillis {
            if finishRequested || cancelRequested || Task.isCancelled {
                return
            }
            let step = min(chunkMillis, totalMillis - elapsed)
            try? await Task.sleep(for: .milliseconds(step))
            elapsed += step
        }
    }
}
