import AppKit
import Combine
import Foundation
import SwiftUI

// MARK: - Permission Onboarding ViewModel (`SPEC §15` + Helper Subprocess Hot-Reload)

@MainActor
final class PermissionOnboardingViewModel: ObservableObject {
    @Published var screenRecordingGranted: Bool
    @Published var accessibilityGranted: Bool
    @Published var waitingForScreenRecording = false
    @Published var waitingForAccessibility = false
    @Published var isRestartingHelper = false
    @Published var manualScrollingModeEnabled: Bool

    private let preferencesStore: PreferencesStore
    private weak var coordinator: (any AppCoordinating)?
    private let dragDockController = PermissionDragDockPanelController()
    private var pollingTask: Task<Void, Never>?
    private var activeObserverCancellable: AnyCancellable?
    private var preferencesCancellable: AnyCancellable?
    private var screenRecordingProbeCounter: Int = 0

    init(
        missingScreenRecording: Bool,
        missingAccessibility: Bool,
        preferencesStore: PreferencesStore,
        coordinator: (any AppCoordinating)?
    ) {
        self.screenRecordingGranted = !missingScreenRecording
        self.accessibilityGranted = !missingAccessibility
        self.manualScrollingModeEnabled = preferencesStore.preferences.manualScrollingMode
        self.preferencesStore = preferencesStore
        self.coordinator = coordinator

        self.preferencesCancellable = preferencesStore.$preferences
            .map(\.manualScrollingMode)
            .removeDuplicates()
            .sink { [weak self] enabled in
                self?.manualScrollingModeEnabled = enabled
            }
    }

    var allGranted: Bool {
        screenRecordingGranted && accessibilityGranted
    }

    /// Backwards-compatible alias used by unit tests.
    var hasTriggeredScreenRecordingFlow: Bool {
        waitingForScreenRecording
    }

    var helperAppDisplayName: String {
        HelperProcessSupervisor.shared.dragTargetAppURL.lastPathComponent
    }

    var usesHelperSubprocess: Bool {
        HelperProcessSupervisor.shared.isHelperAvailable
    }

    func updateMissingFlags(missingScreenRecording: Bool, missingAccessibility: Bool) {
        screenRecordingGranted = !missingScreenRecording
        accessibilityGranted = !missingAccessibility
        if screenRecordingGranted {
            waitingForScreenRecording = false
            dragDockController.updateGrantedStatus(pane: .screenRecording, isGranted: true)
        }
        if accessibilityGranted {
            waitingForAccessibility = false
            dragDockController.updateGrantedStatus(pane: .accessibility, isGranted: true)
        }
        if allGranted {
            stopPolling()
        }
    }

    func startPolling() {
        stopPolling()
        guard !allGranted else { return }

        activeObserverCancellable = NotificationCenter.default
            .publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.refreshStatusAsync(restartHelperIfWaitingForScreenRecording: true)
                }
            }

        guard !UIRuntimeEnvironment.isUnitTestHost else { return }
        pollingTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1500))
                guard !Task.isCancelled else { return }
                let shouldProbeRestart = self.waitingForScreenRecording && !self.screenRecordingGranted
                if shouldProbeRestart {
                    self.screenRecordingProbeCounter += 1
                }
                // Restart the helper subprocess every ~3s while waiting for Screen Recording so newly granted
                // TCC state is picked up live without ever restarting the main Jiest app or this panel.
                let restartHelper = shouldProbeRestart && (self.screenRecordingProbeCounter % 2 == 0)
                await self.refreshStatusAsync(restartHelperIfWaitingForScreenRecording: restartHelper)
                if self.allGranted {
                    return
                }
            }
        }
    }

    func stopPolling() {
        pollingTask?.cancel()
        pollingTask = nil
        activeObserverCancellable?.cancel()
        activeObserverCancellable = nil
    }

    func dismissDragDock() {
        dragDockController.dismiss()
    }

    func refreshStatus() {
        Task { @MainActor [weak self] in
            await self?.refreshStatusAsync(restartHelperIfWaitingForScreenRecording: true)
        }
    }

    func refreshStatusAsync(restartHelperIfWaitingForScreenRecording: Bool = false) async {
        let status: PermissionStatus
        if restartHelperIfWaitingForScreenRecording,
           !screenRecordingGranted,
           HelperProcessSupervisor.shared.isHelperAvailable {
            isRestartingHelper = true
            status = await HelperProcessSupervisor.shared.restartHelperAndCheckPermissions()
            isRestartingHelper = false
        } else if let capture = coordinator?.captureServices.screenCapture {
            status = await capture.checkPermissions()
        } else if HelperProcessSupervisor.shared.isHelperAvailable {
            status = await HelperProcessSupervisor.shared.checkPermissions()
        } else {
            return
        }

        screenRecordingGranted = status.screenRecordingGranted
        accessibilityGranted = status.accessibilityGranted

        if screenRecordingGranted {
            waitingForScreenRecording = false
            dragDockController.updateGrantedStatus(pane: .screenRecording, isGranted: true)
        }
        if accessibilityGranted {
            waitingForAccessibility = false
            dragDockController.updateGrantedStatus(pane: .accessibility, isGranted: true)
        }
        if allGranted {
            stopPolling()
        }
    }

    /// Single-step Screen Recording flow:
    /// 1) Jump directly to System Settings -> Privacy & Security -> Screen & System Audio Recording,
    /// 2) Show the floating draggable `JiestHelper.app` guide dock directly underneath the apps list.
    func openScreenRecordingSettings() {
        waitingForScreenRecording = true
        screenRecordingProbeCounter = 0

        if !UIRuntimeEnvironment.isUnitTestHost {
            SystemSettingsNavigator.open(.screenRecording)
            dragDockController.show(
                for: .screenRecording,
                targetAppURL: HelperProcessSupervisor.shared.dragTargetAppURL,
                isGranted: screenRecordingGranted
            )
        }
        startPolling()
    }

    /// Single-step Accessibility flow:
    /// 1) Jump directly to System Settings -> Privacy & Security -> Accessibility,
    /// 2) Show the floating draggable `JiestHelper.app` guide dock directly underneath the apps list.
    func openAccessibilitySettings() {
        waitingForAccessibility = true

        if !UIRuntimeEnvironment.isUnitTestHost {
            SystemSettingsNavigator.open(.accessibility)
            dragDockController.show(
                for: .accessibility,
                targetAppURL: HelperProcessSupervisor.shared.dragTargetAppURL,
                isGranted: accessibilityGranted
            )
        }
        startPolling()
    }

    /// Fallback relaunch only used when `JiestHelper.app` is unavailable (e.g. standalone dev binary).
    func relaunchApp() {
        guard !UIRuntimeEnvironment.isUnitTestHost else { return }
        let bundleURL = Bundle.main.bundleURL
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: bundleURL, configuration: config) { _, _ in
            Task { @MainActor in
                NSApp.terminate(nil)
            }
        }
    }

    func enableManualScrollingFallback() {
        manualScrollingModeEnabled = true
        preferencesStore.update { $0.manualScrollingMode = true }
    }
}

// MARK: - Permission Onboarding Window Controller

@MainActor
final class PermissionOnboardingWindowController: NSWindowController, NSWindowDelegate {
    static let defaultContentSize = NSSize(width: 492, height: 424)

    let viewModel: PermissionOnboardingViewModel
    private weak var coordinator: (any AppCoordinating)?
    private var languageCancellable: AnyCancellable?
    private(set) var isWindowOpen: Bool = false

    var isOpenForReopen: Bool {
        if UIRuntimeEnvironment.isUnitTestHost {
            return isWindowOpen
        }
        return window?.isVisible == true || window?.isMiniaturized == true
    }

    init(
        missingScreenRecording: Bool,
        missingAccessibility: Bool,
        preferencesStore: PreferencesStore,
        coordinator: (any AppCoordinating)?
    ) {
        let vm = PermissionOnboardingViewModel(
            missingScreenRecording: missingScreenRecording,
            missingAccessibility: missingAccessibility,
            preferencesStore: preferencesStore,
            coordinator: coordinator
        )
        self.viewModel = vm
        self.coordinator = coordinator

        let contentRect = NSRect(origin: .zero, size: Self.defaultContentSize)
        let window = NSWindow(
            contentRect: contentRect,
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: true
        )
        window.title = L10n.tr("permissions.window_title")
        window.isReleasedWhenClosed = false

        super.init(window: window)
        window.delegate = self

        let hosting = NSHostingController(
            rootView: PermissionOnboardingView(viewModel: vm) { [weak self] in
                self?.close()
            }
        )
        hosting.sizingOptions = []
        window.contentViewController = hosting
        window.setContentSize(Self.defaultContentSize)
        window.center()

        languageCancellable = NotificationCenter.default.publisher(for: .jiestLanguageDidChange)
            .sink { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.updateLocalizedWindowTitle()
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.updateLocalizedWindowTitle()
                    }
                }
            }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func updateLocalizedWindowTitle() {
        window?.title = L10n.tr("permissions.window_title")
        if !UIRuntimeEnvironment.isUnitTestHost, window?.isKeyWindow == true {
            AppMainMenuBuilder.installDefaultMainMenu(coordinator: coordinator)
        }
    }

    func present() {
        isWindowOpen = true
        updateLocalizedWindowTitle()
        viewModel.refreshStatus()
        viewModel.startPolling()
        guard !UIRuntimeEnvironment.isUnitTestHost, let window else { return }
        StandaloneWindowPolicy.shared.presentStandaloneWindow(
            window,
            kind: .permissions,
            installMenu: { [weak self] in
                AppMainMenuBuilder.installDefaultMainMenu(coordinator: self?.coordinator)
            }
        )
    }

    func bringToFront() {
        isWindowOpen = true
        updateLocalizedWindowTitle()
        guard !UIRuntimeEnvironment.isUnitTestHost, let window else { return }
        StandaloneWindowPolicy.shared.presentStandaloneWindow(
            window,
            kind: .permissions,
            installMenu: { [weak self] in
                AppMainMenuBuilder.installDefaultMainMenu(coordinator: self?.coordinator)
            }
        )
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard !UIRuntimeEnvironment.isUnitTestHost else { return }
        if let keyWindow = (notification.object as? NSWindow) ?? window {
            StandaloneWindowPolicy.shared.registerWindow(keyWindow, kind: .permissions)
        }
        AppMainMenuBuilder.installDefaultMainMenu(coordinator: coordinator)
    }

    func windowWillClose(_ notification: Notification) {
        isWindowOpen = false
        if !UIRuntimeEnvironment.isUnitTestHost,
           let closingWindow = (notification.object as? NSWindow) ?? window {
            StandaloneWindowPolicy.shared.unregisterWindow(closingWindow)
        }
        viewModel.stopPolling()
        viewModel.dismissDragDock()
    }
}

// MARK: - SwiftUI Permission Sheet View

private struct PermissionOnboardingView: View {
    @ObservedObject var viewModel: PermissionOnboardingViewModel
    @ObservedObject private var localization = LocalizationManager.shared
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: viewModel.allGranted ? "checkmark.shield.fill" : "lock.shield")
                    .font(.system(size: 28, weight: .medium))
                    .foregroundStyle(viewModel.allGranted ? Color.green : Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.tr("permissions.header_title"))
                        .font(.system(size: 15, weight: .semibold))
                    Text(
                        viewModel.usesHelperSubprocess
                            ? L10n.tr("permissions.header_subtitle_helper", viewModel.helperAppDisplayName)
                            : L10n.tr("permissions.header_subtitle")
                    )
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                if viewModel.allGranted {
                    Text(L10n.tr("permissions.status.all_ready"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.green)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.green.opacity(0.14)))
                        .fixedSize()
                }
            }

            permissionCard(
                title: L10n.tr("permissions.screen_recording.title"),
                description: L10n.tr("permissions.screen_recording.description"),
                isGranted: viewModel.screenRecordingGranted,
                isWaiting: viewModel.waitingForScreenRecording,
                waitingHint: viewModel.usesHelperSubprocess
                    ? L10n.tr("permissions.screen_recording.helper_waiting_hint", viewModel.helperAppDisplayName)
                    : L10n.tr("permissions.screen_recording.relaunch_hint"),
                showFallbackRelaunch: !viewModel.usesHelperSubprocess && viewModel.waitingForScreenRecording,
                onOpenSettings: { viewModel.openScreenRecordingSettings() },
                onRelaunch: { viewModel.relaunchApp() }
            )

            permissionCard(
                title: L10n.tr("permissions.accessibility.title"),
                description: L10n.tr("permissions.accessibility.description"),
                isGranted: viewModel.accessibilityGranted,
                isWaiting: viewModel.waitingForAccessibility,
                waitingHint: L10n.tr("permissions.accessibility.helper_waiting_hint", viewModel.helperAppDisplayName),
                showFallbackRelaunch: false,
                onOpenSettings: { viewModel.openAccessibilitySettings() },
                onRelaunch: nil
            )

            if !viewModel.accessibilityGranted {
                HStack(spacing: 6) {
                    Image(systemName: viewModel.manualScrollingModeEnabled ? "checkmark.circle.fill" : "info.circle")
                        .foregroundStyle(viewModel.manualScrollingModeEnabled ? Color.green : Color.secondary)
                    if viewModel.manualScrollingModeEnabled {
                        Text(L10n.tr("permissions.accessibility.manual_enabled"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    } else {
                        Text(L10n.tr("permissions.accessibility.fallback_prompt"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Button(L10n.tr("permissions.accessibility.enable_manual")) {
                            viewModel.enableManualScrollingFallback()
                        }
                        .font(.system(size: 11))
                        .buttonStyle(.link)
                        .fixedSize()
                    }
                }
            }

            Spacer(minLength: 4)

            HStack {
                Button(L10n.tr("permissions.action.refresh")) {
                    viewModel.refreshStatus()
                }
                .controlSize(.regular)
                .disabled(viewModel.isRestartingHelper)
                .fixedSize()

                if viewModel.isRestartingHelper {
                    ProgressView()
                        .controlSize(.small)
                        .padding(.leading, 4)
                }

                Spacer()

                Button(L10n.tr("common.done"), action: onClose)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .fixedSize()
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .environment(\.locale, localization.resolvedLanguage.locale)
    }

    private func permissionCard(
        title: String,
        description: String,
        isGranted: Bool,
        isWaiting: Bool,
        waitingHint: String,
        showFallbackRelaunch: Bool,
        onOpenSettings: @escaping () -> Void,
        onRelaunch: (() -> Void)?
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                HStack(spacing: 4) {
                    Image(systemName: isGranted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    Text(isGranted ? L10n.tr("permissions.status.granted") : L10n.tr("permissions.status.required"))
                }
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(isGranted ? Color.green : Color.orange)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    Capsule().fill((isGranted ? Color.green : Color.orange).opacity(0.14))
                )
                .fixedSize()
            }

            Text(description)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if !isGranted {
                if isWaiting {
                    HStack(spacing: 6) {
                        Image(systemName: "hand.draw")
                            .font(.system(size: 11))
                            .foregroundStyle(Color.accentColor)
                        Text(waitingHint)
                            .font(.system(size: 10.5))
                            .foregroundStyle(Color.accentColor)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                HStack(spacing: 8) {
                    Button(L10n.tr("permissions.action.open_settings_guide"), action: onOpenSettings)
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .fixedSize()

                    if showFallbackRelaunch, let onRelaunch {
                        Button(L10n.tr("permissions.action.relaunch"), action: onRelaunch)
                            .controlSize(.small)
                            .buttonStyle(.bordered)
                            .fixedSize()
                    }
                }
            } else {
                HStack(spacing: 8) {
                    Button(L10n.tr("permissions.action.open_settings"), action: onOpenSettings)
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                        .fixedSize()
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: BSTheme.cornerRadiusMedium, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: BSTheme.cornerRadiusMedium, style: .continuous)
                .strokeBorder(
                    isWaiting && !isGranted ? Color.accentColor.opacity(0.4) : Color.primary.opacity(0.1),
                    lineWidth: 1
                )
        )
    }
}
