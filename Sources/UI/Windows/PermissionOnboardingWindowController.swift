import AppKit
import Combine
import Foundation
import SwiftUI

// MARK: - Permission Onboarding ViewModel (`SPEC §15`)

@MainActor
final class PermissionOnboardingViewModel: ObservableObject {
    @Published var screenRecordingGranted: Bool
    @Published var accessibilityGranted: Bool
    @Published var hasTriggeredScreenRecordingFlow = false
    @Published var manualScrollingModeEnabled: Bool

    private let preferencesStore: PreferencesStore
    private weak var coordinator: (any AppCoordinating)?
    private var pollingTask: Task<Void, Never>?
    private var activeObserverCancellable: AnyCancellable?
    private var preferencesCancellable: AnyCancellable?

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

    func updateMissingFlags(missingScreenRecording: Bool, missingAccessibility: Bool) {
        screenRecordingGranted = !missingScreenRecording
        accessibilityGranted = !missingAccessibility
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
                    await self?.refreshStatusAsync()
                }
            }

        guard !UIRuntimeEnvironment.isUnitTestHost else { return }
        pollingTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1500))
                guard !Task.isCancelled else { return }
                await self.refreshStatusAsync()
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

    func refreshStatus() {
        Task { @MainActor [weak self] in
            await self?.refreshStatusAsync()
        }
    }

    func refreshStatusAsync() async {
        guard let capture = coordinator?.captureServices.screenCapture else { return }
        let status = await capture.checkPermissions()
        screenRecordingGranted = status.screenRecordingGranted
        accessibilityGranted = status.accessibilityGranted
        if allGranted {
            stopPolling()
        }
    }

    func requestScreenRecording() {
        hasTriggeredScreenRecordingFlow = true
        guard let capture = coordinator?.captureServices.screenCapture else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let granted = await capture.requestScreenRecordingPermission()
            self.screenRecordingGranted = granted
            if self.allGranted {
                self.stopPolling()
            }
        }
    }

    func requestAccessibility() {
        guard let capture = coordinator?.captureServices.screenCapture else { return }
        accessibilityGranted = capture.requestAccessibilityPermission(prompt: true)
        if allGranted {
            stopPolling()
        }
    }

    func openScreenRecordingSettings() {
        hasTriggeredScreenRecordingFlow = true
        guard !UIRuntimeEnvironment.isUnitTestHost,
              let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    func openAccessibilitySettings() {
        guard !UIRuntimeEnvironment.isUnitTestHost,
              let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else {
            return
        }
        NSWorkspace.shared.open(url)
    }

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
    static let defaultContentSize = NSSize(width: 480, height: 436)

    let viewModel: PermissionOnboardingViewModel
    private var languageCancellable: AnyCancellable?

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

        let contentRect = NSRect(origin: .zero, size: Self.defaultContentSize)
        let window = NSWindow(
            contentRect: contentRect,
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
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
        fatalError("init(coder:) has not been implemented")
    }

    func updateLocalizedWindowTitle() {
        window?.title = L10n.tr("permissions.window_title")
    }

    func present() {
        updateLocalizedWindowTitle()
        viewModel.refreshStatus()
        viewModel.startPolling()
        guard !UIRuntimeEnvironment.isUnitTestHost else { return }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        viewModel.stopPolling()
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
                    Text(L10n.tr("permissions.header_subtitle"))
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
                showRelaunch: true,
                emphasizeRelaunch: viewModel.hasTriggeredScreenRecordingFlow,
                relaunchHint: viewModel.hasTriggeredScreenRecordingFlow ? L10n.tr("permissions.screen_recording.relaunch_hint") : nil,
                onRequest: { viewModel.requestScreenRecording() },
                onOpenSettings: { viewModel.openScreenRecordingSettings() },
                onRelaunch: { viewModel.relaunchApp() }
            )

            permissionCard(
                title: L10n.tr("permissions.accessibility.title"),
                description: L10n.tr("permissions.accessibility.description"),
                isGranted: viewModel.accessibilityGranted,
                showRelaunch: false,
                emphasizeRelaunch: false,
                relaunchHint: nil,
                onRequest: { viewModel.requestAccessibility() },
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
                .fixedSize()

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
        showRelaunch: Bool,
        emphasizeRelaunch: Bool,
        relaunchHint: String?,
        onRequest: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void,
        onRelaunch: (() -> Void)?
    ) -> some View {
        VStack(alignment: .leading, spacing: 7) {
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
                if let relaunchHint {
                    Text(relaunchHint)
                        .font(.system(size: 10.5))
                        .foregroundStyle(Color.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 8) {
                    if emphasizeRelaunch {
                        Button(L10n.tr("permissions.action.request"), action: onRequest)
                            .controlSize(.small)
                            .buttonStyle(.bordered)
                            .fixedSize()
                    } else {
                        Button(L10n.tr("permissions.action.request"), action: onRequest)
                            .controlSize(.small)
                            .buttonStyle(.borderedProminent)
                            .fixedSize()
                    }
                    Button(L10n.tr("permissions.action.open_settings"), action: onOpenSettings)
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                        .fixedSize()
                    if showRelaunch, let onRelaunch {
                        if emphasizeRelaunch {
                            Button(L10n.tr("permissions.action.relaunch"), action: onRelaunch)
                                .controlSize(.small)
                                .buttonStyle(.borderedProminent)
                                .fixedSize()
                        } else {
                            Button(L10n.tr("permissions.action.relaunch"), action: onRelaunch)
                                .controlSize(.small)
                                .buttonStyle(.bordered)
                                .fixedSize()
                        }
                    }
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
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
        )
    }
}
