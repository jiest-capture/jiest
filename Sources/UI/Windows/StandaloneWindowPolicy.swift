import AppKit
import CoreGraphics
import Foundation

/// Manages Jiest's `NSApplication.ActivationPolicy` and Space-safe standalone window
/// presentation so the app stays quiet in the menu bar (`LSUIElement = true`) while
/// no standalone windows are open, and transitions cleanly to `.regular` (Dock icon,
/// Cmd+Tab, independent system menu bar) whenever at least one standalone window
/// (`editor`, `preferences`, `uploads`, or `permissions`) is open.
@MainActor
final class StandaloneWindowPolicy {
    enum WindowKind: String, Sendable {
        case editor
        case preferences
        case uploads
        case permissions
    }

    static let shared = StandaloneWindowPolicy()

    /// Fired whenever the *applied* policy actually transitions (e.g. `.accessory` -> `.regular`
    /// or `.regular` -> `.accessory`). Useful for deterministic headless unit tests.
    var onPolicyChange: ((NSApplication.ActivationPolicy) -> Void)?

    /// Current number of live, weakly-referenced standalone windows.
    var trackedWindowCount: Int {
        compactDeadReferences()
        return trackedWindows.count
    }

    /// Immediate target policy derived from live window count.
    /// Returns `.regular` when `trackedWindowCount > 0`, otherwise `.accessory`.
    var desiredActivationPolicy: NSApplication.ActivationPolicy {
        trackedWindowCount > 0 ? .regular : .accessory
    }

    /// The last policy that was applied (or emitted to `onPolicyChange`).
    private(set) var appliedActivationPolicy: NSApplication.ActivationPolicy = .accessory

    /// Most recently focused or presented standalone window, if still alive and tracked.
    var mostRecentlyFocusedWindow: NSWindow? {
        compactDeadReferences()
        guard let window = mostRecentlyFocusedWindowRef,
              trackedWindows[ObjectIdentifier(window)] != nil else {
            return nil
        }
        return window
    }

    private let downgradeDelay: Duration
    private let promotionSettleTimeout: Duration
    private let desktopPromotionSettleTimeout: Duration
    private let spaceAlignmentCheckDelays: [Duration]
    private let spaceAlignmentGuardDuration: Duration
    private let isUnitTestHost: () -> Bool
    private let systemPolicyApplier: @MainActor (NSApplication.ActivationPolicy) -> Void
    private let isRunningApplicationRegular: @MainActor () -> Bool
    private let isApplicationActive: @MainActor () -> Bool
    private let isFrontmostAppDesktopFallback: @MainActor () -> Bool
    private let activateApplication: @MainActor () -> Void
    private let isForeignFullScreenSpaceActive: @MainActor (NSScreen?) -> Bool
    private let isWindowVisible: @MainActor (NSWindow) -> Bool
    private let isWindowOnActiveSpace: @MainActor (NSWindow) -> Bool
    private let isWindowFullScreen: @MainActor (NSWindow) -> Bool
    private let orderWindowOut: @MainActor (NSWindow) -> Void
    private let orderWindowFront: @MainActor (NSWindow) -> Void
    private let spaceNotificationCenter: NotificationCenter

    private var trackedWindows: [ObjectIdentifier: WeakWindowEntry] = [:]
    private weak var mostRecentlyFocusedWindowRef: NSWindow?
    private var pendingDowngradeTask: Task<Void, Never>?
    private var pendingPresentationTask: Task<Void, Never>?
    private var spaceAlignmentTasks: [Task<Void, Never>] = []
    private var spaceChangeObserver: NSObjectProtocol?
    private weak var guardedWindowRef: NSWindow?
    private var presentationGeneration: UInt64 = 0
    private var promotionInitiatedAt: ContinuousClock.Instant?
    private var observedSpaceChangeDuringSettle = false

    init(
        downgradeDelay: Duration = .milliseconds(150),
        promotionSettleTimeout: Duration = .milliseconds(120),
        desktopPromotionSettleTimeout: Duration = .milliseconds(40),
        spaceAlignmentCheckDelays: [Duration] = [
            .milliseconds(220),
            .milliseconds(520),
            .milliseconds(900)
        ],
        spaceAlignmentGuardDuration: Duration = .milliseconds(1400),
        isUnitTestHost: @escaping () -> Bool = { UIRuntimeEnvironment.isUnitTestHost },
        systemPolicyApplier: @escaping @MainActor (NSApplication.ActivationPolicy) -> Void = { policy in
            guard let app = NSApp else { return }
            if app.activationPolicy() != policy {
                app.setActivationPolicy(policy)
            }
        },
        isRunningApplicationRegular: @escaping @MainActor () -> Bool = {
            NSRunningApplication.current.activationPolicy == .regular
        },
        isApplicationActive: @escaping @MainActor () -> Bool = {
            NSApp?.isActive ?? false
        },
        isFrontmostAppDesktopFallback: @escaping @MainActor () -> Bool = {
            guard let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else {
                return true
            }
            return bundleID == Bundle.main.bundleIdentifier || bundleID == "com.apple.finder"
        },
        activateApplication: @escaping @MainActor () -> Void = {
            NSApp?.activate(ignoringOtherApps: true)
        },
        isForeignFullScreenSpaceActive: @escaping @MainActor (NSScreen?) -> Bool = { screen in
            StandaloneWindowPolicy.detectForeignFullScreenSpaceActive(on: screen)
        },
        isWindowVisible: @escaping @MainActor (NSWindow) -> Bool = { window in
            window.isVisible
        },
        isWindowOnActiveSpace: @escaping @MainActor (NSWindow) -> Bool = { window in
            window.isOnActiveSpace
        },
        isWindowFullScreen: @escaping @MainActor (NSWindow) -> Bool = { window in
            window.styleMask.contains(.fullScreen)
        },
        orderWindowOut: @escaping @MainActor (NSWindow) -> Void = { window in
            window.orderOut(nil)
        },
        orderWindowFront: @escaping @MainActor (NSWindow) -> Void = { window in
            window.makeKeyAndOrderFront(nil)
        },
        spaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter
    ) {
        self.downgradeDelay = downgradeDelay
        self.promotionSettleTimeout = promotionSettleTimeout
        self.desktopPromotionSettleTimeout = desktopPromotionSettleTimeout
        self.spaceAlignmentCheckDelays = spaceAlignmentCheckDelays
        self.spaceAlignmentGuardDuration = spaceAlignmentGuardDuration
        self.isUnitTestHost = isUnitTestHost
        self.systemPolicyApplier = systemPolicyApplier
        self.isRunningApplicationRegular = isRunningApplicationRegular
        self.isApplicationActive = isApplicationActive
        self.isFrontmostAppDesktopFallback = isFrontmostAppDesktopFallback
        self.activateApplication = activateApplication
        self.isForeignFullScreenSpaceActive = isForeignFullScreenSpaceActive
        self.isWindowVisible = isWindowVisible
        self.isWindowOnActiveSpace = isWindowOnActiveSpace
        self.isWindowFullScreen = isWindowFullScreen
        self.orderWindowOut = orderWindowOut
        self.orderWindowFront = orderWindowFront
        self.spaceNotificationCenter = spaceNotificationCenter
    }

    /// Starts promoting the app to `.regular` *before* constructing a standalone `NSWindow`
    /// so WindowServer begins transitioning away from `.accessory` as early as possible.
    func prepareForRegularPresentation() {
        cancelPendingDowngrade()
        applyPolicyImmediatelyIfNeeded(.regular)
    }

    /// Registers an open standalone window and immediately promotes the app to `.regular`
    /// when transitioning from `0` to `>= 1` tracked windows.
    func registerWindow(_ window: NSWindow, kind: WindowKind? = nil) {
        compactDeadReferences()

        let id = ObjectIdentifier(window)
        trackedWindows[id] = WeakWindowEntry(window: window, kind: kind)
        mostRecentlyFocusedWindowRef = window

        // Cancel any pending downgrade so single-window reuse
        // (`presentWindow()` followed by `previousController.close()`) never flickers the Dock.
        cancelPendingDowngrade()

        applyPolicyImmediatelyIfNeeded(.regular)
    }

    /// Returns whether `window` is currently tracked as an active standalone window.
    func isWindowTracked(_ window: NSWindow) -> Bool {
        compactDeadReferences()
        return trackedWindows[ObjectIdentifier(window)] != nil
    }

    /// Unregisters a closing standalone window. When the count drops to `0`, schedules a
    /// debounced downgrade to `.accessory` (or applies immediately when `debounce == false`
    /// or `downgradeDelay == .zero`).
    func unregisterWindow(_ window: NSWindow, debounce: Bool = true) {
        let id = ObjectIdentifier(window)
        trackedWindows.removeValue(forKey: id)
        if mostRecentlyFocusedWindowRef === window {
            mostRecentlyFocusedWindowRef = nil
        }
        if guardedWindowRef === window {
            cancelPendingPresentationAndAlignment()
        }
        compactDeadReferences()

        guard trackedWindows.isEmpty else {
            return
        }

        if debounce {
            scheduleDowngradeToAccessory()
        } else {
            cancelPendingDowngrade()
            applyPolicyImmediatelyIfNeeded(.accessory)
        }
    }

    /// Presents a standalone `.regular` window without racing WindowServer's `.accessory -> .regular`
    /// promotion or stranding the window on a foreign full-screen Space when macOS slides to Desktop 1.
    func presentStandaloneWindow(
        _ window: NSWindow,
        kind: WindowKind,
        installMenu: @escaping @MainActor () -> Void,
        afterOrderFront: (@MainActor () -> Void)? = nil
    ) {
        let wasAlreadyRegular = (appliedActivationPolicy == .regular)
        registerWindow(window, kind: kind)
        cancelPendingPresentationAndAlignment()

        presentationGeneration &+= 1
        let generation = presentationGeneration
        guardedWindowRef = window

        installMenu()

        let recentlyPromoted = isWithinPromotionSettleWindow()
        let needsPromotionSettle = (!wasAlreadyRegular || recentlyPromoted)
            && (promotionSettleTimeout > .zero || desktopPromotionSettleTimeout > .zero)

        let wasVisibleBefore = isWindowVisible(window) && !window.isMiniaturized
        let foreignFullScreenAtStart = isForeignFullScreenSpaceActive(window.screen)

        if !needsPromotionSettle {
            promotionInitiatedAt = nil
            performOrderFrontAndAlign(
                window,
                generation: generation,
                wasVisibleBefore: wasVisibleBefore,
                foreignFullScreenAtStart: foreignFullScreenAtStart,
                installMenu: installMenu,
                afterOrderFront: afterOrderFront
            )
            return
        }

        // We just promoted `.accessory -> .regular`. Let WindowServer commit the policy change
        // before mapping/ordering the window so it never binds onto a foreign full-screen Space
        // right before macOS slides to the main Desktop Space.
        if foreignFullScreenAtStart {
            activateApplication()
        }

        let maxDelay = foreignFullScreenAtStart ? promotionSettleTimeout : desktopPromotionSettleTimeout
        pendingPresentationTask = Task { @MainActor [weak self, weak window] in
            guard let self, let window else { return }
            await self.waitForRegularPromotionToSettle(
                generation: generation,
                maxDelay: maxDelay,
                expectSpaceChange: foreignFullScreenAtStart
            )
            guard self.presentationGeneration == generation,
                  self.isWindowTracked(window) else {
                return
            }
            self.pendingPresentationTask = nil
            self.promotionInitiatedAt = nil
            self.performOrderFrontAndAlign(
                window,
                generation: generation,
                wasVisibleBefore: wasVisibleBefore,
                foreignFullScreenAtStart: foreignFullScreenAtStart,
                installMenu: installMenu,
                afterOrderFront: afterOrderFront
            )
        }
    }

    /// Cancels any pending downgrade task without altering the current tracked window set.
    func cancelPendingDowngrade() {
        pendingDowngradeTask?.cancel()
        pendingDowngradeTask = nil
    }

    /// Evaluates dead weak references and forces the applied policy to match
    /// `desiredActivationPolicy` immediately.
    func reconcileNow() {
        cancelPendingDowngrade()
        compactDeadReferences()
        applyPolicyImmediatelyIfNeeded(desiredActivationPolicy)
    }

    /// Clears tracked windows and resets applied policy for isolated unit tests.
    func resetForTesting() {
        cancelPendingDowngrade()
        cancelPendingPresentationAndAlignment()
        trackedWindows.removeAll()
        mostRecentlyFocusedWindowRef = nil
        appliedActivationPolicy = .accessory
        promotionInitiatedAt = nil
        presentationGeneration = 0
    }

    // MARK: - Foreign Full-Screen Space Detection

    /// Returns `true` when the display for `screen` currently shows another app's native
    /// Full Screen Space backdrop (`layer == -1` spanning the display, owned by another PID).
    static func detectForeignFullScreenSpaceActive(on screen: NSScreen? = NSScreen.main) -> Bool {
        let targetFrame = screen?.frame ?? NSScreen.main?.frame
        guard let targetFrame, targetFrame.width > 0, targetFrame.height > 0 else { return false }
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }

        let selfPID = ProcessInfo.processInfo.processIdentifier
        let primaryHeight = CaptureCoordinateConverter.currentPrimaryDisplayHeight()
        let quartzDisplayFrame = CGRect(
            x: targetFrame.origin.x,
            y: primaryHeight - targetFrame.maxY,
            width: targetFrame.width,
            height: targetFrame.height
        )

        for info in list {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == -1,
                  let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t, ownerPID != selfPID,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict) else {
                continue
            }
            if abs(bounds.minX - quartzDisplayFrame.minX) <= 2,
               abs(bounds.minY - quartzDisplayFrame.minY) <= 2,
               abs(bounds.width - quartzDisplayFrame.width) <= 2,
               abs(bounds.height - quartzDisplayFrame.height) <= 2 {
                return true
            }
        }
        return false
    }

    // MARK: - Private Presentation & Space Alignment

    private func isWithinPromotionSettleWindow() -> Bool {
        guard let initiated = promotionInitiatedAt else { return false }
        let elapsed = ContinuousClock.now - initiated
        if elapsed >= .milliseconds(250) {
            promotionInitiatedAt = nil
            return false
        }
        return true
    }

    private func waitForRegularPromotionToSettle(
        generation: UInt64,
        maxDelay: Duration,
        expectSpaceChange: Bool
    ) async {
        guard maxDelay > .zero else { return }

        observedSpaceChangeDuringSettle = false
        var observer: NSObjectProtocol?
        if expectSpaceChange {
            observer = spaceNotificationCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.observedSpaceChangeDuringSettle = true
                }
            }
        }
        defer {
            if let observer {
                spaceNotificationCenter.removeObserver(observer)
            }
            observedSpaceChangeDuringSettle = false
        }

        let deadline = ContinuousClock.now + maxDelay
        let pollStep = Duration.milliseconds(15)

        // Always yield at least one short turn so WindowServer processes `setActivationPolicy(.regular)`.
        try? await Task.sleep(for: min(pollStep, maxDelay))

        while !Task.isCancelled && presentationGeneration == generation {
            let policyReady = isRunningApplicationRegular()
            let spaceReady = !expectSpaceChange || observedSpaceChangeDuringSettle || !isForeignFullScreenSpaceActive(guardedWindowRef?.screen)
            if policyReady && spaceReady {
                return
            }
            let now = ContinuousClock.now
            if now >= deadline {
                return
            }
            let remaining = deadline - now
            try? await Task.sleep(for: min(pollStep, remaining))
        }
    }

    private func performOrderFrontAndAlign(
        _ window: NSWindow,
        generation: UInt64,
        wasVisibleBefore: Bool,
        foreignFullScreenAtStart: Bool,
        installMenu: @escaping @MainActor () -> Void,
        afterOrderFront: (@MainActor () -> Void)?
    ) {
        guard presentationGeneration == generation, isWindowTracked(window) else { return }

        installMenu()

        if window.isMiniaturized {
            window.deminiaturize(nil)
        }

        let windowIsFullScreen = isWindowFullScreen(window)
        let activeSpaceIsForeignFullScreen = isForeignFullScreenSpaceActive(window.screen)

        // When reopening a previously closed window (`isReleasedWhenClosed = false`) on a normal
        // Desktop Space, pull it onto the active Desktop Space instead of jumping back to its old Space.
        // Never use `.moveToActiveSpace` while still on a foreign Full Screen Space or on a fullscreen window.
        let shouldMoveOffscreenWindowToActiveDesktop =
            !wasVisibleBefore &&
            !windowIsFullScreen &&
            !activeSpaceIsForeignFullScreen &&
            !isWindowOnActiveSpace(window)

        if shouldMoveOffscreenWindowToActiveDesktop {
            orderWindowOntoCurrentActiveSpace(
                window,
                needsOrderOutFirst: false,
                installMenu: installMenu,
                afterOrderFront: afterOrderFront
            )
        } else {
            activateApplication()
            orderWindowFront(window)
            afterOrderFront?()
        }

        guard !windowIsFullScreen else {
            cancelSpaceAlignmentGuard()
            return
        }

        let needsSpaceGuard = foreignFullScreenAtStart || activeSpaceIsForeignFullScreen || !isWindowOnActiveSpace(window)
        if needsSpaceGuard {
            armSpaceAlignmentGuard(
                for: window,
                generation: generation,
                startedFromForeignFullScreen: foreignFullScreenAtStart || activeSpaceIsForeignFullScreen,
                installMenu: installMenu,
                afterOrderFront: afterOrderFront
            )
        } else {
            cancelSpaceAlignmentGuard()
        }
    }

    private func armSpaceAlignmentGuard(
        for window: NSWindow,
        generation: UInt64,
        startedFromForeignFullScreen: Bool,
        installMenu: @escaping @MainActor () -> Void,
        afterOrderFront: (@MainActor () -> Void)?
    ) {
        cancelSpaceAlignmentGuard()
        guardedWindowRef = window

        spaceChangeObserver = spaceNotificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                guard let self, let window else { return }
                self.reconcilePresentedWindowSpaceIfNeeded(
                    window,
                    generation: generation,
                    startedFromForeignFullScreen: startedFromForeignFullScreen,
                    installMenu: installMenu,
                    afterOrderFront: afterOrderFront
                )
            }
        }

        for delay in spaceAlignmentCheckDelays {
            let task = Task { @MainActor [weak self, weak window] in
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
                guard let self, let window, !Task.isCancelled else { return }
                self.reconcilePresentedWindowSpaceIfNeeded(
                    window,
                    generation: generation,
                    startedFromForeignFullScreen: startedFromForeignFullScreen,
                    installMenu: installMenu,
                    afterOrderFront: afterOrderFront
                )
            }
            spaceAlignmentTasks.append(task)
        }

        if spaceAlignmentGuardDuration > .zero {
            let expirationTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: self?.spaceAlignmentGuardDuration ?? .milliseconds(1400))
                } catch {
                    return
                }
                guard let self, !Task.isCancelled, self.presentationGeneration == generation else { return }
                self.cancelSpaceAlignmentGuard()
            }
            spaceAlignmentTasks.append(expirationTask)
        }
    }

    private func reconcilePresentedWindowSpaceIfNeeded(
        _ window: NSWindow,
        generation: UInt64,
        startedFromForeignFullScreen: Bool,
        installMenu: @escaping @MainActor () -> Void,
        afterOrderFront: (@MainActor () -> Void)?
    ) {
        guard presentationGeneration == generation,
              isWindowTracked(window),
              isWindowVisible(window),
              !isWindowFullScreen(window) else {
            cancelSpaceAlignmentGuard()
            return
        }

        // Wait if macOS has not finished sliding off the foreign full-screen Space,
        // or if the user explicitly switched to another app.
        let canReclaimFocus = isApplicationActive()
            || (startedFromForeignFullScreen && isFrontmostAppDesktopFallback())
        guard canReclaimFocus, !isForeignFullScreenSpaceActive(window.screen) else {
            return
        }

        if isWindowOnActiveSpace(window) {
            cancelSpaceAlignmentGuard()
            return
        }

        // macOS landed on the Desktop Space while this standalone window remained stranded on
        // another Space (e.g. the foreign full-screen Space behind). Re-home it cleanly here.
        let hasMultipleTabs = (window.tabGroup?.windows.count ?? 0) > 1
        orderWindowOntoCurrentActiveSpace(
            window,
            needsOrderOutFirst: !hasMultipleTabs,
            installMenu: installMenu,
            afterOrderFront: afterOrderFront
        )
        cancelSpaceAlignmentGuard()
    }

    private func orderWindowOntoCurrentActiveSpace(
        _ window: NSWindow,
        needsOrderOutFirst: Bool,
        installMenu: @escaping @MainActor () -> Void,
        afterOrderFront: (@MainActor () -> Void)?
    ) {
        let hadMoveToActiveSpace = window.collectionBehavior.contains(.moveToActiveSpace)
        let hadCanJoinAllSpaces = window.collectionBehavior.contains(.canJoinAllSpaces)

        if needsOrderOutFirst {
            orderWindowOut(window)
        }
        window.collectionBehavior.remove(.canJoinAllSpaces)
        window.collectionBehavior.insert(.moveToActiveSpace)
        installMenu()
        activateApplication()
        orderWindowFront(window)
        afterOrderFront?()

        DispatchQueue.main.async { [weak window] in
            guard let window else { return }
            if !hadMoveToActiveSpace {
                window.collectionBehavior.remove(.moveToActiveSpace)
            }
            if hadCanJoinAllSpaces {
                window.collectionBehavior.insert(.canJoinAllSpaces)
            }
        }
    }

    private func cancelPendingPresentationAndAlignment() {
        pendingPresentationTask?.cancel()
        pendingPresentationTask = nil
        cancelSpaceAlignmentGuard()
    }

    private func cancelSpaceAlignmentGuard() {
        if let observer = spaceChangeObserver {
            spaceNotificationCenter.removeObserver(observer)
            spaceChangeObserver = nil
        }
        for task in spaceAlignmentTasks {
            task.cancel()
        }
        spaceAlignmentTasks.removeAll()
        guardedWindowRef = nil
    }

    // MARK: - Private Policy Transitions

    private func scheduleDowngradeToAccessory() {
        if downgradeDelay == .zero {
            cancelPendingDowngrade()
            applyPolicyImmediatelyIfNeeded(.accessory)
            return
        }

        cancelPendingDowngrade()
        let delay = downgradeDelay
        pendingDowngradeTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }

            guard let self, !Task.isCancelled else { return }
            self.pendingDowngradeTask = nil
            self.compactDeadReferences()

            if self.trackedWindows.isEmpty {
                self.applyPolicyImmediatelyIfNeeded(.accessory)
            }
        }
    }

    private func applyPolicyImmediatelyIfNeeded(_ nextPolicy: NSApplication.ActivationPolicy) {
        guard nextPolicy != appliedActivationPolicy else { return }

        if nextPolicy == .regular {
            promotionInitiatedAt = ContinuousClock.now
        } else {
            promotionInitiatedAt = nil
            cancelPendingPresentationAndAlignment()
        }

        appliedActivationPolicy = nextPolicy

        if !isUnitTestHost() {
            systemPolicyApplier(nextPolicy)
        }

        onPolicyChange?(nextPolicy)
    }

    private func compactDeadReferences() {
        trackedWindows = trackedWindows.filter { $0.value.window != nil }
        if let focused = mostRecentlyFocusedWindowRef, trackedWindows[ObjectIdentifier(focused)] == nil {
            mostRecentlyFocusedWindowRef = nil
        }
    }
}

private struct WeakWindowEntry {
    weak var window: NSWindow?
    let kind: StandaloneWindowPolicy.WindowKind?
}
