import AppKit
import CoreGraphics
import Foundation

@MainActor
internal final class ScrollingCaptureService: ScrollingCaptureServicing {
    private let preferencesStore: PreferencesStore
    private let backend: any ScreenCaptureBackend
    private let presentInteractiveUI: Bool
    private let autoStepIntervalOverride: TimeInterval?
    private let manualPollIntervalSeconds: TimeInterval
    private let frameBudget: Duration
    private let onFrameProcessing: (@Sendable (Int) -> Void)?
    private var active: Run?
    var isCapturing: Bool { active != nil }

    @MainActor
    private final class Run {
        var worker = ScrollingCaptureWorker()
        let notify: @Sendable (ScrollingCaptureState) -> Void
        var selector: AreaCaptureOverlayCoordinator?
        var hud: ScrollingCaptureHUDOverlay?
        var capturingFrames = false
        var hasFrame = false
        var assembling = false
        var finish = false
        var cancelled = false
        var restart = false
        var switchToManual = false
        var toggleMode = false
        var undo = false
        var paused = false
        private var cancelStep: (() -> Void)?
        private var preview: Task<Void, Never>?
        private var nextPreview = ContinuousClock.now
        private(set) var revision = 0

        init(notify: @escaping @Sendable (ScrollingCaptureState) -> Void) {
            self.notify = notify
        }

        func check() throws {
            guard !cancelled, !Task.isCancelled else { throw CancellationError() }
        }

        func step<T: Sendable>(
            deadline: ContinuousClock.Instant? = nil,
            _ operation: @escaping @MainActor () async throws -> T
        ) async throws -> T {
            try check()
            let version = revision
            let pending = ScrollingCaptureStep<T>()
            cancelStep = { pending.cancel() }
            defer { cancelStep = nil }
            let value = try await pending.run(deadline: deadline, operation: operation)
            try check()
            guard version == revision else { throw CancellationError() }
            if let deadline, ContinuousClock.now >= deadline { throw ScrollingStitchError.timedOut }
            return value
        }

        func sleep(seconds: TimeInterval) async throws {
            guard seconds > 0 else { return }
            try await step { try await Task.sleep(for: .seconds(seconds)) }
        }

        func interrupt() {
            guard capturingFrames, !assembling, hasFrame || restart else { return }
            revision += 1
            if restart || undo { preview?.cancel() }
            cancelStep?()
        }

        func dismiss() {
            cancelStep?()
            preview?.cancel()
            selector?.cancel()
            selector = nil
            hud?.dismiss()
            hud = nil
        }

        func report(_ snapshot: ScrollingImageStitcher, maxHeight: Int, manual: Bool, changed: Bool) {
            notify(.capturing(frameCount: snapshot.frameCount, stitchedPixelHeight: snapshot.currentHeight,
                              maxHeight: maxHeight, isManual: manual))
            guard changed, let hud, !cancelled else { return }
            let width = snapshot.width
            let height = snapshot.currentHeight
            let count = snapshot.frameCount
            hud.update(widthPixels: width, heightPixels: height, frameCount: count, maxHeight: maxHeight)
            preview?.cancel()
            let due = nextPreview
            preview = Task(priority: .utility) { [weak self, weak hud, worker] in
                do {
                    if due > .now { try await Task.sleep(until: due, clock: .continuous) }
                    try Task.checkCancellation()
                    self?.nextPreview = .now.advanced(by: .milliseconds(250))
                    let image = try await worker.preview(snapshot)
                    try Task.checkCancellation()
                    hud?.update(widthPixels: width, heightPixels: height, frameCount: count,
                                maxHeight: maxHeight, previewImage: image)
                } catch {
                    // A slow or superseded preview must not fail the capture.
                }
            }
        }

        func beginAssembly() {
            assembling = true
            preview?.cancel()
            notify(.stitching)
        }
    }

    init(
        preferencesStore: PreferencesStore,
        backend: any ScreenCaptureBackend = LiveScreenCaptureBackend(),
        presentInteractiveUI: Bool = true,
        autoStepIntervalOverride: TimeInterval? = nil,
        manualPollIntervalSeconds: TimeInterval = 0.12,
        frameBudget: Duration = ScrollingCaptureWorker.defaultFrameBudget,
        onFrameProcessing: (@Sendable (Int) -> Void)? = nil
    ) {
        self.preferencesStore = preferencesStore
        self.backend = backend
        self.presentInteractiveUI = presentInteractiveUI
        self.autoStepIntervalOverride = autoStepIntervalOverride
        self.manualPollIntervalSeconds = max(0.005, manualPollIntervalSeconds)
        self.frameBudget = frameBudget
        self.onFrameProcessing = onFrameProcessing
    }

    func startScrollingCapture(
        direction: ScrollDirection,
        in rect: CGRect?,
        options: CaptureOptions,
        onStateChange: @escaping @Sendable (ScrollingCaptureState) -> Void
    ) async throws -> CaptureResult {
        guard active == nil else { throw JiestError.captureCancelled }
        let run = Run(notify: onStateChange)
        active = run
        defer {
            if active === run {
                active = nil
                run.dismiss()
            }
        }
        return try await withTaskCancellationHandler {
            do {
                let result = try await capture(run, direction: direction, rect: rect, options: options)
                try run.check()
                onStateChange(.completed)
                return result
            } catch {
                if run.cancelled || Task.isCancelled || error is CancellationError || (error as? JiestError) == .captureCancelled {
                    cancel(run)
                    throw JiestError.captureCancelled
                }
                if case ScrollingStitchError.timedOut = error {
                    let failure = JiestError.scrollingCaptureFailed(L10n.tr("error.scrolling_timeout"))
                    onStateChange(.failed(failure.localizedDescription))
                    throw failure
                }
                onStateChange(.failed(error.localizedDescription))
                throw error
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel(run) }
        }
    }

    private func selectTarget(_ run: Run, rect: CGRect?) async throws -> CGRect {
        let region: CGRect
        if let rect {
            region = rect.standardized
        } else {
            guard presentInteractiveUI else { throw JiestError.captureCancelled }
            run.notify(.selectingArea)
            let displays = try await run.step(deadline: .now.advanced(by: .seconds(10))) { [backend] in
                try await backend.availableDisplays()
            }
            guard !displays.isEmpty else { throw JiestError.noDisplayAvailable }
            let prefs = preferencesStore.preferences
            let selector = AreaCaptureOverlayCoordinator(
                mode: .legacy, displays: displays, frozenSnapshots: [], availableWindows: [],
                primaryDisplayHeight: backend.primaryDisplayHeight(),
                initialMouseQuartz: backend.currentMouseLocationQuartz(),
                unit: prefs.measurementUnit, colorFormat: prefs.defaultColorFormat,
                allowWindowSwitch: false, showQuickActionBar: false
            )
            run.selector = selector
            let outcome = await selector.run()
            run.selector = nil
            try run.check()
            switch outcome {
            case .rect(let selectedRect), .quickAction(let selectedRect, _):
                region = selectedRect.standardized
            case .window(let window):
                region = window.frame.standardized
            case .windows(let windows):
                guard let first = windows.first else { throw JiestError.captureCancelled }
                region = windows.dropFirst().reduce(first.frame.standardized) { $0.union($1.frame.standardized) }
            case .cancelled:
                throw JiestError.captureCancelled
            }
            try await run.sleep(seconds: 0.035)
        }
        guard region.width >= 8, region.height >= 8 else { throw JiestError.invalidCaptureRect }
        return region
    }

    private func showHUD(
        _ run: Run, target: CGRect, direction: ScrollDirection, manual: Bool, fallback: Bool, maxHeight: Int
    ) async throws -> Set<CGWindowID> {
        guard presentInteractiveUI else { return [] }
        let displays = try await run.step(deadline: .now.advanced(by: .seconds(10))) { [backend] in
            (try? await backend.availableDisplays()) ?? []
        }
        let display = CaptureCoordinateConverter.displayIntersectingMost(quartzRect: target, displays: displays) ?? displays.first
        func control(_ action: @escaping @MainActor (ScrollingCaptureService) -> Void) -> @MainActor () -> Void {
            { [weak self, weak run] in
                guard let self, let run, self.active === run else { return }
                action(self)
            }
        }
        let hud = ScrollingCaptureHUDOverlay(
            targetRectQuartz: target,
            displayFrameQuartz: display?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900),
            primaryDisplayHeight: backend.primaryDisplayHeight(),
            direction: direction, isManual: manual, maxHeight: maxHeight,
            onStopOrDone: control { $0.finishScrollingCapture() },
            onCancel: control { $0.cancelScrollingCapture() },
            onRestart: control { $0.requestRestartScrollingCapture() },
            onToggleMode: control { $0.requestToggleScrollingMode() },
            onTogglePause: control { $0.requestTogglePauseScrolling() },
            onUndoLastFrame: control { $0.requestUndoLastFrame() }
        )
        run.hud = hud
        hud.show()
        if fallback { warnManual(run) }
        return Set(hud.excludedWindowIDs)
    }

    private func warnManual(_ run: Run) {
        run.hud?.showStatusBanner(
            message: L10n.tr("capture_hud.scrolling.fallback_manual_accessibility"), isWarning: true
        )
    }

    private func capture(
        _ run: Run, direction: ScrollDirection, rect: CGRect?, options: CaptureOptions
    ) async throws -> CaptureResult {
        let permissions = try await run.step(deadline: .now.advanced(by: .seconds(10))) { [backend] in
            await backend.scrollingPermissions()
        }
        guard permissions.screenRecordingGranted else { throw JiestError.screenRecordingPermissionDenied }
        let target = try await selectTarget(run, rect: rect)
        try run.check()
        let fallback = !options.manualScrollingMode && !permissions.accessibilityGranted
        var manual = options.manualScrollingMode || fallback
        let maxHeight = options.scrollingMaxHeight
        let excluded = try await showHUD(run, target: target, direction: direction, manual: manual,
                                        fallback: fallback, maxHeight: maxHeight)
        let horizontal = direction == .right
        let empty = ScrollingImageStitcher(direction: horizontal ? .down : direction, maxHeight: maxHeight)
        var snapshot = empty
        var displayID: CGDirectDisplayID?
        var scale: CGFloat = 1
        var unchanged = 0
        var noOverlap = 0
        var autoSteps = 0
        var timedOut = false
        var nextProcessing = ContinuousClock.now
        run.capturingFrames = true
        while !run.finish || !run.hasFrame {
            try run.check()
            let version = run.revision
            do {
                if run.switchToManual || run.toggleMode {
                    let wantsManual = run.switchToManual || !manual
                    run.switchToManual = false
                    run.toggleMode = false
                    if wantsManual {
                        manual = true
                    } else {
                        let current = try await run.step(deadline: .now.advanced(by: .seconds(10))) { [backend] in
                            await backend.scrollingPermissions()
                        }
                        if current.accessibilityGranted {
                            manual = false
                            run.hud?.clearStatusBanner()
                        } else { warnManual(run) }
                    }
                    unchanged = 0
                    noOverlap = 0
                    run.hud?.setManualMode(manual)
                    if run.hasFrame { run.report(snapshot, maxHeight: maxHeight, manual: manual, changed: false) }
                }

                if run.undo {
                    run.undo = false
                    if snapshot.canUndo {
                        snapshot = try await run.step(deadline: .now.advanced(by: frameBudget)) { [worker = run.worker, snapshot] in
                            try await worker.undo(snapshot)
                        }
                        unchanged = 0
                        noOverlap = 0
                        run.hud?.clearStatusBanner()
                        run.report(snapshot, maxHeight: maxHeight, manual: manual, changed: true)
                    }
                }

                let reset = !run.hasFrame || run.restart
                if run.paused && !reset {
                    try await run.sleep(seconds: 60)
                    continue
                }
                if !reset {
                    if manual {
                        try await run.sleep(seconds: manualPollIntervalSeconds)
                    } else {
                        autoSteps += 1
                        if autoSteps > 400 { break }
                        let delta = computeScrollWheelDeltaPixels(
                            viewportHeightPoints: horizontal ? target.width : target.height,
                            direction: direction, reverseScrollDirection: options.scrollingReverseDirection,
                            scrollableBodyRatio: snapshot.effectiveScrollableBodyRatio,
                            isInitialStep: snapshot.frameCount <= 1
                        )
                        let interval = autoStepIntervalOverride ?? options.scrollingStepIntervalSeconds
                        let center = CGPoint(x: target.midX, y: target.midY)
                        for (index, part) in [delta / 2, delta - delta / 2].enumerated() {
                            let posted = try await run.step(deadline: .now.advanced(by: .seconds(3))) { [backend] in
                                await backend.postScrollingEvent(
                                    at: center, deltaPixelsX: horizontal ? part : 0, deltaPixelsY: horizontal ? 0 : part
                                )
                            }
                            guard posted else {
                                manual = true
                                run.hud?.setManualMode(true)
                                warnManual(run)
                                run.report(snapshot, maxHeight: maxHeight, manual: true, changed: false)
                                break
                            }
                            if index == 0, interval >= 0.05 { try await run.sleep(seconds: min(0.03, interval * 0.2)) }
                        }
                        if manual { continue }
                        try await run.sleep(seconds: interval)
                    }
                }

                let captured = try await run.step(deadline: .now.advanced(by: .seconds(10))) { [backend] in
                    try await backend.captureScreenRect(
                        target, includeCursor: false, excludeSelfWindows: options.excludeSelfWindows,
                        additionalExcludedWindowIDs: excluded
                    )
                }
                // Wheel settle and capture time count towards the idle interval between expensive frames.
                if !reset, nextProcessing > .now {
                    try await run.step { [nextProcessing] in
                        try await Task.sleep(until: nextProcessing, clock: .continuous)
                    }
                }
                let deadline = ContinuousClock.now.advanced(by: frameBudget)
                let prior = reset ? empty : snapshot
                let frame = try await run.step(deadline: deadline) { [worker = run.worker, onFrameProcessing] in
                    try await worker.append(captured.image, to: prior, horizontal: horizontal,
                                            deadline: deadline, onFrameProcessing: onFrameProcessing)
                }
                nextProcessing = .now.advanced(by: frame.elapsed * 0.4)
                if reset {
                    guard frame.stitcher.frameCount > 0 else {
                        throw JiestError.scrollingCaptureFailed(L10n.tr("error.scrolling_stitch_failed"))
                    }
                    displayID = captured.displayID
                    scale = captured.scaleFactor
                    autoSteps = 0
                    run.restart = false
                }
                snapshot = frame.stitcher
                run.hasFrame = true
                switch frame.outcome {
                case .initialized, .stitched, .reachedMaxHeight:
                    unchanged = 0
                    noOverlap = 0
                    if !reset || !fallback { run.hud?.clearStatusBanner() }
                    run.report(snapshot, maxHeight: maxHeight, manual: manual, changed: true)
                    if case .reachedMaxHeight = frame.outcome { run.finish = true }
                case .unchanged:
                    noOverlap = 0
                    unchanged += 1
                    if !manual, unchanged >= 2 { run.finish = true }
                case .noOverlapFound:
                    unchanged = 0
                    noOverlap += 1
                    run.hud?.showStatusBanner(
                        message: L10n.tr("capture_hud.scrolling.no_overlap_warning"), isWarning: true
                    )
                    if !manual, noOverlap >= 3 {
                        if presentInteractiveUI {
                            run.paused = true
                            run.hud?.setPaused(true)
                        } else {
                            run.finish = true
                        }
                    }
                }
            } catch {
                try run.check()
                if version != run.revision { continue }
                if case ScrollingStitchError.timedOut = error, run.hasFrame {
                    timedOut = true
                    break
                }
                throw error
            }
        }

        try run.check()
        run.beginAssembly()
        // A cancelled frame may still be inside a system draw. Finish from the immutable committed snapshot.
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        let image = try await run.step(deadline: deadline) { [snapshot] in
            try await ScrollingCaptureWorker().assemble(snapshot, horizontal: horizontal, deadline: deadline)
        }
        let metadata = CaptureMetadata(
            capturedAt: Date(),
            mode: direction == .down ? .scrollingDown : (horizontal ? .scrollingRight : .scrollingUp),
            displayID: displayID, captureRect: target, backingScaleFactor: scale, isScrollingCapture: true
        )
        var result = CaptureResult(image: image, scaleFactor: scale, metadata: metadata)
        result.scrollingTimedOut = timedOut
        return result
    }

    func finishScrollingCapture() {
        guard let run = active else { return }
        run.finish = true
        run.interrupt()
    }

    func requestRestartScrollingCapture() {
        guard let run = active, !run.assembling else { return }
        run.restart = true
        run.interrupt()
        run.worker = ScrollingCaptureWorker()
    }

    func requestSwitchToManualScrolling() {
        guard let run = active else { return }
        run.switchToManual = true
        run.interrupt()
    }

    func requestToggleScrollingMode() {
        guard let run = active else { return }
        run.toggleMode = true
        run.interrupt()
    }

    func requestTogglePauseScrolling() {
        guard let run = active, !run.assembling else { return }
        run.paused.toggle()
        run.hud?.setPaused(run.paused)
        run.interrupt()
    }

    func requestUndoLastFrame() {
        guard let run = active else { return }
        run.undo = true
        run.interrupt()
    }

    func cancelScrollingCapture() {
        if let active { cancel(active) }
    }

    private func cancel(_ run: Run) {
        guard active === run else { return }
        active = nil
        run.cancelled = true
        run.dismiss()
        run.notify(.cancelled)
    }

    /// Computes the active axis delta for `CGEvent(scrollWheelEvent2Source:units:.pixel)`.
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
        // Negative deltas reveal lower rows on wheel 1 and right-hand columns on wheel 2.
        var sign: Int32 = direction == .up ? 1 : -1
        if reverseScrollDirection {
            sign = -sign
        }
        return magnitude * sign
    }
}
