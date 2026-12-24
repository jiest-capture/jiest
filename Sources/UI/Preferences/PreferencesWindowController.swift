import AppKit
import Combine
import Foundation
import SwiftUI

// MARK: - Preferences Window Controller (`SPEC §13`)

@MainActor
final class PreferencesWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    static let defaultContentSize = NSSize(width: 700, height: 590)

    let viewModel: PreferencesViewModel
    private weak var coordinator: (any AppCoordinating)?
    private var languageCancellable: AnyCancellable?
    private var windowCloseCancellable: AnyCancellable?
    private(set) var isWindowOpen: Bool = false

    var isOpenForReopen: Bool {
        if UIRuntimeEnvironment.isUnitTestHost {
            return isWindowOpen
        }
        return window?.isVisible == true || window?.isMiniaturized == true
    }

    init(
        initialTab: PreferencesTab = .general,
        preferencesStore: PreferencesStore,
        tools: ToolsModuleServices,
        system: SystemModuleServices,
        coordinator: (any AppCoordinating)?
    ) {
        let vm = PreferencesViewModel(
            initialTab: initialTab,
            preferencesStore: preferencesStore,
            tools: tools,
            system: system,
            coordinator: coordinator
        )
        self.viewModel = vm
        self.coordinator = coordinator

        let contentRect = NSRect(origin: .zero, size: Self.defaultContentSize)
        let window = PreferencesWindow(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: true
        )
        window.title = L10n.tr("preferences.window_title")
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 680, height: 540)

        super.init(window: window)
        window.delegate = self
        let hosting = NSHostingController(rootView: PreferencesRootView(viewModel: vm))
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

        windowCloseCancellable = NotificationCenter.default.publisher(for: NSWindow.willCloseNotification, object: window)
            .sink { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.viewModel.lockPrivacyVault()
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.viewModel.lockPrivacyVault()
                    }
                }
            }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateLocalizedWindowTitle() {
        window?.title = L10n.tr("preferences.window_title")
        if window?.isKeyWindow == true && !UIRuntimeEnvironment.isUnitTestHost {
            PreferencesMainMenuBuilder.installMainMenu(target: self)
        }
    }

    func present(tab: PreferencesTab?) {
        viewModel.lockPrivacyVault()
        if let tab {
            viewModel.selectedTab = tab
        }
        isWindowOpen = true
        updateLocalizedWindowTitle()
        if !UIRuntimeEnvironment.isUnitTestHost {
            viewModel.loadS3SecretFromKeychain()
            viewModel.loadGitHubTokenFromKeychain()
        }
        viewModel.refreshHotkeyDiagnostics()
        guard !UIRuntimeEnvironment.isUnitTestHost, let window else { return }
        StandaloneWindowPolicy.shared.presentStandaloneWindow(
            window,
            kind: .preferences,
            installMenu: { [weak self] in
                guard let self else { return }
                PreferencesMainMenuBuilder.installMainMenu(target: self)
            }
        )
    }

    func bringToFront() {
        isWindowOpen = true
        updateLocalizedWindowTitle()
        guard !UIRuntimeEnvironment.isUnitTestHost, let window else { return }
        StandaloneWindowPolicy.shared.presentStandaloneWindow(
            window,
            kind: .preferences,
            installMenu: { [weak self] in
                guard let self else { return }
                PreferencesMainMenuBuilder.installMainMenu(target: self)
            }
        )
    }

    // MARK: - NSWindowDelegate

    func windowDidBecomeKey(_ notification: Notification) {
        guard !UIRuntimeEnvironment.isUnitTestHost else { return }
        if let keyWindow = (notification.object as? NSWindow) ?? window {
            StandaloneWindowPolicy.shared.registerWindow(keyWindow, kind: .preferences)
        }
        PreferencesMainMenuBuilder.installMainMenu(target: self)
    }

    func windowWillClose(_ notification: Notification) {
        isWindowOpen = false
        viewModel.lockPrivacyVault()
        if !UIRuntimeEnvironment.isUnitTestHost,
           let closingWindow = (notification.object as? NSWindow) ?? window {
            StandaloneWindowPolicy.shared.unregisterWindow(closingWindow)
        }
    }

    // MARK: - Menu Actions

    @objc func menuSelectTab(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let tab = PreferencesTab(rawValue: raw) else { return }
        viewModel.selectedTab = tab
    }

    @objc func menuShowEditor(_ sender: Any?) {
        coordinator?.bringEditorToFront()
    }

    @objc func menuOpenPreferences(_ sender: Any?) {
        present(tab: nil)
    }

    @objc func menuShowLibrary(_ sender: Any?) {
        coordinator?.showLibraryPopover()
    }

    @objc func menuShowUploads(_ sender: Any?) {
        coordinator?.showUploadsWindow()
    }

    @objc func menuShowPermissions(_ sender: Any?) {
        coordinator?.showPermissionCheckSheet()
    }

    // MARK: - NSMenuItemValidation

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(menuSelectTab(_:)) {
            if let raw = menuItem.representedObject as? String,
               let tab = PreferencesTab(rawValue: raw) {
                menuItem.state = (viewModel.selectedTab == tab) ? .on : .off
            } else {
                menuItem.state = .off
            }
            return true
        }
        return true
    }
}

extension Notification.Name {
    static let jiestPreferencesDidResignTextFocus = Notification.Name("com.jiest.preferences.didResignTextFocus")
}

/// Custom NSWindow for Preferences that resigns text-input focus when clicking outside editable text fields.
@MainActor
final class PreferencesWindow: NSWindow {
    override func sendEvent(_ event: NSEvent) {
        var shouldResignAfterEvent = false
        if event.type == .leftMouseDown {
            let clickedTextInput = isClickInsideEditableTextInput(event)
            if !clickedTextInput {
                if isTextInputResponder(firstResponder) {
                    resignTextInputFocus()
                }
                shouldResignAfterEvent = true
            }
        }
        super.sendEvent(event)
        if shouldResignAfterEvent, isTextInputResponder(firstResponder) {
            resignTextInputFocus()
        }
    }

    private func resignTextInputFocus() {
        if !makeFirstResponder(nil) {
            endEditing(for: nil)
            _ = makeFirstResponder(nil)
        }
        NotificationCenter.default.post(name: .jiestPreferencesDidResignTextFocus, object: self)
    }

    private func isClickInsideEditableTextInput(_ event: NSEvent) -> Bool {
        let pointInContentSuperview = contentView?.superview?.convert(event.locationInWindow, from: nil)
            ?? event.locationInWindow
        let hitView = contentView?.hitTest(pointInContentSuperview)
        return isEditableTextInputView(hitView)
    }

    private func isTextInputResponder(_ responder: NSResponder?) -> Bool {
        if responder is NSText {
            return true
        }
        if let textField = responder as? NSTextField {
            return textField.isEditable
        }
        return false
    }

    private func isEditableTextInputView(_ view: NSView?) -> Bool {
        var current = view
        while let v = current {
            if let textView = v as? NSTextView, textView.isEditable || textView.isFieldEditor {
                return true
            }
            if let textField = v as? NSTextField, textField.isEditable {
                return true
            }
            current = v.superview
        }
        return false
    }
}

// MARK: - Root Sidebar Navigation View

struct PreferencesRootView: View {
    @ObservedObject var viewModel: PreferencesViewModel
    @ObservedObject private var localization = LocalizationManager.shared

    var body: some View {
        PreferencesSearchBar(viewModel: viewModel) {
        VStack(spacing: 0) {
            Divider()

            HStack(spacing: 0) {
                VStack(spacing: 3) {
                    ForEach(PreferencesTab.allCases, id: \.self) { tab in
                        PreferencesTabButton(
                            tab: tab,
                            isSelected: viewModel.selectedTab == tab
                        ) {
                            viewModel.selectedTab = tab
                        }
                    }
                    Spacer()
                }
                .padding(.horizontal, 8)
                .padding(.top, 10)
                .frame(width: 172)
                .background(BSVisualEffectView(material: .sidebar, blendingMode: .withinWindow))

                Divider()

                ScrollViewReader { proxy in
                    ScrollView {
                        Group {
                            switch viewModel.selectedTab {
                            case .general:
                                GeneralPreferencesTab(viewModel: viewModel, focus: .general)
                            case .capture:
                                GeneralPreferencesTab(viewModel: viewModel, focus: .capture)
                            case .recording:
                                GeneralPreferencesTab(viewModel: viewModel, focus: .recording)
                            case .editor:
                                GeneralPreferencesTab(viewModel: viewModel, focus: .editor)
                            case .saveAndExport:
                                SaveAndExportPreferencesTab(viewModel: viewModel)
                            case .hotkeys:
                                HotkeysPreferencesTab(viewModel: viewModel)
                            case .privacy:
                                PrivacyPreferencesTab(viewModel: viewModel)
                            case .advanced:
                                AdvancedPreferencesTab(viewModel: viewModel)
                            }
                        }
                        .padding(20)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onChange(of: viewModel.preferenceFocusGeneration) { _, _ in
                        scrollToFocusedPreference(proxy)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .environment(\.locale, localization.resolvedLanguage.locale)
        .sheet(item: $viewModel.activeConflictGuide) { context in
            HotkeyConflictGuideView(viewModel: viewModel, context: context)
        }
        .sheet(item: $viewModel.editingCustomRedactionRule) { rule in
            CustomRedactionRuleEditorSheet(viewModel: viewModel, rule: rule)
        }
    }

    private func scrollToFocusedPreference(_ proxy: ScrollViewProxy) {
        let generation = viewModel.preferenceFocusGeneration
        let itemID = viewModel.focusedPreferenceID
        let sectionID = viewModel.focusedSectionID
        Task { @MainActor in
            for delay in [UInt64(40_000_000), UInt64(160_000_000)] {
                try? await Task.sleep(nanoseconds: delay)
                guard viewModel.preferenceFocusGeneration == generation else { return }
                withAnimation(.easeInOut(duration: 0.25)) {
                    if let sectionID {
                        proxy.scrollTo(sectionID, anchor: .top)
                    }
                    if let itemID, itemID != sectionID {
                        proxy.scrollTo(itemID, anchor: .center)
                    }
                }
            }
        }
    }
}

// MARK: - Sidebar Preferences Tab Row Button

private struct PreferencesTabButton: View {
    let tab: PreferencesTab
    let isSelected: Bool
    let action: () -> Void

    private var tabShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall + 2, style: .continuous)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: tab.systemImageName)
                    .font(.system(size: 13.5, weight: isSelected ? .semibold : .regular))
                    .frame(width: 18)
                Text(tab.displayName)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 32, maxHeight: 32, alignment: .leading)
            .contentShape(tabShape)
        }
        .buttonStyle(PreferencesTabButtonStyle(isSelected: isSelected, shape: tabShape))
        .contentShape(tabShape)
        .accessibilityIdentifier("preferences.tab.\(tab.rawValue)")
    }
}

private struct PreferencesTabButtonStyle: ButtonStyle {
    let isSelected: Bool
    let shape: RoundedRectangle

    func makeBody(configuration: Configuration) -> some View {
        PreferencesTabButtonBody(
            configuration: configuration,
            isSelected: isSelected,
            shape: shape
        )
    }
}

private struct PreferencesTabButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let isSelected: Bool
    let shape: RoundedRectangle

    @State private var isHovered: Bool = false

    private var fillColor: Color {
        if isSelected {
            return Color.accentColor.opacity(configuration.isPressed ? 0.22 : 0.15)
        }
        if configuration.isPressed {
            return Color.primary.opacity(0.11)
        }
        if isHovered {
            return Color.primary.opacity(0.06)
        }
        return Color.clear
    }

    private var borderColor: Color {
        if isSelected {
            return Color.accentColor.opacity(0.22)
        }
        if isHovered {
            return Color.primary.opacity(0.08)
        }
        return Color.clear
    }

    var body: some View {
        configuration.label
            .background(shape.fill(fillColor))
            .overlay(shape.strokeBorder(borderColor, lineWidth: 1))
            .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
            .contentShape(shape)
            .onHover { hovering in
                isHovered = hovering
            }
            .bsPointingHandCursor()
            .animation(.easeOut(duration: 0.12), value: isHovered)
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
    }
}

// MARK: - Tab 1: General

private enum PreferencesPaneFocus {
    case general
    case capture
    case recording
    case editor
}

private struct GeneralPreferencesTab: View {
    @ObservedObject var viewModel: PreferencesViewModel
    var focus: PreferencesPaneFocus = .general
    @ObservedObject private var localization = LocalizationManager.shared

    private func row<Content: View>(_ id: String, @ViewBuilder content: () -> Content) -> some View {
        content().preferenceSearchAnchor(id, isFocused: viewModel.focusedPreferenceID == id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if focus == .recording {
                recordingWorkflowSection
            }
            if focus == .editor {
                editorWorkflowSection
            }
            if focus == .general || focus == .capture {
            sectionCard(id: "general.startup", title: L10n.tr("preferences.general.section.startup_capture"), focusedID: viewModel.focusedPreferenceID) {
                row("general.language") {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Label(L10n.tr("preferences.general.language"), systemImage: "globe")
                        Spacer()
                        Picker(
                            L10n.tr("preferences.general.language"),
                            selection: Binding(
                                get: { viewModel.preferences.appLanguage },
                                set: { viewModel.setAppLanguage($0) }
                            )
                        ) {
                            ForEach(AppLanguage.allCases) { language in
                                Text(language.pickerDisplayName()).tag(language)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 240)
                        .id(localization.revision)
                    }
                    Text(L10n.tr("preferences.general.language_hint"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                }

                Divider().opacity(0.5)

                row("general.launch_at_login") {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(
                        L10n.tr("preferences.general.launch_at_login"),
                        isOn: Binding(
                            get: { viewModel.preferences.launchAtLogin },
                            set: { viewModel.setLaunchAtLogin($0) }
                        )
                    )
                    if let loginError = viewModel.launchAtLoginError {
                        Text(loginError)
                            .font(.system(size: 11))
                            .foregroundStyle(.red)
                    }
                }
                }

                Divider().opacity(0.5)

                row("capture.area_mode") {
                HStack {
                    Text(L10n.tr("preferences.general.area_capture_mode"))
                    Spacer()
                    Picker(
                        L10n.tr("preferences.general.area_capture_mode"),
                        selection: Binding(
                            get: { viewModel.preferences.areaCaptureMode },
                            set: { mode in viewModel.mutate { $0.areaCaptureMode = mode } }
                        )
                    ) {
                        ForEach(AreaCaptureMode.allCases, id: \.self) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 240)
                    .id(localization.revision)
                }
                }

                row("capture.include_cursor") {
                Toggle(
                    L10n.tr("preferences.general.include_cursor"),
                    isOn: Binding(
                        get: { viewModel.preferences.includeCursor },
                        set: { v in viewModel.mutate { $0.includeCursor = v } }
                    )
                )
                }

                row("capture.smart_element") {
                Toggle(
                    L10n.tr("preferences.general.smart_element_detection"),
                    isOn: Binding(
                        get: { viewModel.preferences.enableSmartElementDetection },
                        set: { v in viewModel.mutate { $0.enableSmartElementDetection = v } }
                    )
                )
                }

                row("capture.confirm_before_finish") {
                Toggle(
                    L10n.tr("preferences.general.confirm_before_finish"),
                    isOn: Binding(
                        get: { viewModel.preferences.areaCaptureConfirmBeforeFinish },
                        set: { v in viewModel.mutate { $0.areaCaptureConfirmBeforeFinish = v } }
                    )
                )
                }

                row("general.persist_pinned") {
                Toggle(
                    L10n.tr("preferences.general.persist_pinned_windows"),
                    isOn: Binding(
                        get: { viewModel.preferences.persistPinnedWindows },
                        set: { v in viewModel.mutate { $0.persistPinnedWindows = v } }
                    )
                )
                }

                row("capture.delay") {
                HStack {
                    Text(L10n.tr("preferences.general.default_delay_timer"))
                    Spacer()
                    Stepper(
                        value: Binding(
                            get: { viewModel.preferences.defaultDelaySeconds },
                            set: { v in viewModel.mutate { $0.defaultDelaySeconds = max(1, min(60, v)) } }
                        ),
                        in: 1...60
                    ) {
                        Text(L10n.tr("common.seconds_count", viewModel.preferences.defaultDelaySeconds))
                            .font(.system(size: 12, design: .monospaced))
                    }
                }
                }

                Divider().opacity(0.5)

                row("recording.fps") {
                HStack {
                    Text(L10n.tr("preferences.recording.default_fps"))
                    Spacer()
                    Picker(
                        L10n.tr("preferences.recording.default_fps"),
                        selection: Binding(
                            get: { viewModel.preferences.recordingConfig.fps },
                            set: { v in viewModel.mutate { $0.recordingConfig.fps = v } }
                        )
                    ) {
                        Text("15 FPS").tag(15)
                        Text("24 FPS").tag(24)
                        Text("30 FPS").tag(30)
                        Text("60 FPS").tag(60)
                    }
                    .labelsHidden()
                    .frame(width: 140)
                    .id(localization.revision)
                }
                }

                row("recording.system_audio") {
                Toggle(
                    L10n.tr("preferences.recording.capture_system_audio"),
                    isOn: Binding(
                        get: { viewModel.preferences.recordingConfig.captureSystemAudio },
                        set: { v in viewModel.mutate { $0.recordingConfig.captureSystemAudio = v } }
                    )
                )
                }

                row("recording.max_duration") {
                HStack {
                    Text(L10n.tr("preferences.recording.max_duration"))
                    Spacer()
                    Stepper(
                        value: Binding(
                            get: { viewModel.preferences.recordingConfig.maxDurationSeconds },
                            set: { v in viewModel.mutate { $0.recordingConfig.maxDurationSeconds = max(10, min(600, v)) } }
                        ),
                        in: 10...600,
                        step: 10
                    ) {
                        Text("\(viewModel.preferences.recordingConfig.maxDurationSeconds)s")
                            .font(.system(size: 12, design: .monospaced))
                    }
                }
                }
            }

            sectionCard(id: "general.after_capture", title: L10n.tr("preferences.general.section.after_capture"), focusedID: viewModel.focusedPreferenceID) {
                row("capture.auto_copy") {
                Toggle(
                    L10n.tr("preferences.general.auto_copy_after_capture"),
                    isOn: Binding(
                        get: { viewModel.preferences.afterCaptureActions.contains(.copy) },
                        set: { viewModel.setAfterCaptureFlag(.copy, enabled: $0) }
                    )
                )
                }

                Divider().opacity(0.5)

                HStack(alignment: .center, spacing: 16) {
                    Text(L10n.tr("preferences.general.after_screenshot"))
                    Spacer()
                    row("capture.after_show") {
                    Toggle(
                        L10n.tr("preferences.general.after_show"),
                        isOn: Binding(
                            get: { viewModel.preferences.afterCaptureActions.contains(.show) },
                            set: { viewModel.setAfterCaptureFlag(.show, enabled: $0) }
                        )
                    )
                    }
                    row("capture.after_save") {
                    Toggle(
                        L10n.tr("preferences.general.after_save"),
                        isOn: Binding(
                            get: { viewModel.preferences.afterCaptureActions.contains(.save) },
                            set: { viewModel.setAfterCaptureFlag(.save, enabled: $0) }
                        )
                    )
                    }
                }

                row("capture.after_auto_redact") {
                Toggle(
                    L10n.tr("preferences.general.auto_redact_on_capture"),
                    isOn: Binding(
                        get: { viewModel.preferences.autoRedactionConfig.autoRedactOnCapture },
                        set: { enabled in viewModel.mutate { $0.autoRedactionConfig.autoRedactOnCapture = enabled } }
                    )
                )
                }

                row("capture.area_post_action") {
                HStack {
                    Text(L10n.tr("preferences.general.after_area_crop_show"))
                    Spacer()
                    Picker(
                        L10n.tr("preferences.general.after_area_crop_show"),
                        selection: Binding(
                            get: { viewModel.preferences.areaPostAction },
                            set: { v in viewModel.mutate { $0.areaPostAction = v } }
                        )
                    ) {
                        ForEach(AreaPostAction.allCases, id: \.self) { action in
                            Text(action.displayName).tag(action)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 280)
                    .id(localization.revision)
                }
                }

                row("capture.thumbnail_closing") {
                HStack {
                    Text(L10n.tr("preferences.general.hide_preview_thumbnail"))
                    Spacer()
                    Picker(
                        L10n.tr("preferences.general.hide_preview_thumbnail"),
                        selection: Binding(
                            get: { viewModel.preferences.thumbnailClosingMode },
                            set: { v in viewModel.mutate { $0.thumbnailClosingMode = v } }
                        )
                    ) {
                        ForEach(ThumbnailClosingMode.allCases, id: \.self) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 240)
                    .id(localization.revision)
                }
                }

                Divider().opacity(0.5)

                HStack(spacing: 16) {
                    Text(L10n.tr("preferences.general.esc_action"))
                    Spacer()
                    row("capture.esc_copy") {
                        Text(L10n.tr("editor.close.copy_on_escape"))
                            .foregroundStyle(.secondary)
                    }
                    row("capture.esc_save") {
                    Toggle(
                        L10n.tr("preferences.general.save_image"),
                        isOn: Binding(
                            get: { viewModel.preferences.escHideSaveImage },
                            set: { v in viewModel.mutate { $0.escHideSaveImage = v } }
                        )
                    )
                    }
                }

                row("capture.confirmation") {
                HStack {
                    Text(L10n.tr("preferences.general.confirmation_notification"))
                    Spacer()
                    Picker(
                        L10n.tr("preferences.general.confirmation_notification"),
                        selection: Binding(
                            get: { viewModel.preferences.confirmationStyle },
                            set: { v in viewModel.mutate { $0.confirmationStyle = v } }
                        )
                    ) {
                        ForEach(ConfirmationNotificationStyle.allCases, id: \.self) { style in
                            Text(style.displayName).tag(style)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 210)
                    .id(localization.revision)
                }
                }
            }
            }

            if focus == .general || focus == .editor {
            sectionCard(id: "general.appearance", title: L10n.tr("preferences.general.section.editor_appearance"), focusedID: viewModel.focusedPreferenceID) {
                row("editor.appearance") {
                HStack {
                    Text(L10n.tr("preferences.general.appearance"))
                    Spacer()
                    Picker(
                        L10n.tr("preferences.general.appearance"),
                        selection: Binding(
                            get: { viewModel.appearanceMode },
                            set: { viewModel.setAppearance($0) }
                        )
                    ) {
                        ForEach(BSAppearanceMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 220)
                    .id(localization.revision)
                }
                }

                row("editor.measurement_unit") {
                HStack {
                    Text(L10n.tr("preferences.general.measurement_unit"))
                    Spacer()
                    Picker(
                        L10n.tr("preferences.general.measurement_unit"),
                        selection: Binding(
                            get: { viewModel.preferences.measurementUnit },
                            set: { v in viewModel.mutate { $0.measurementUnit = v } }
                        )
                    ) {
                        Text(MeasurementUnit.pixels.fullDisplayName).tag(MeasurementUnit.pixels)
                        Text(MeasurementUnit.points.fullDisplayName).tag(MeasurementUnit.points)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 250)
                    .id(localization.revision)
                }
                }

                row("editor.color_format") {
                HStack {
                    Text(L10n.tr("preferences.general.color_copy_format"))
                    Spacer()
                    Picker(
                        L10n.tr("preferences.general.color_copy_format"),
                        selection: Binding(
                            get: { viewModel.preferences.defaultColorFormat },
                            set: { v in viewModel.mutate { $0.defaultColorFormat = v } }
                        )
                    ) {
                        ForEach(ColorCopyFormat.allCases, id: \.self) { fmt in
                            Text(fmt.displayName).tag(fmt)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 170)
                    .id(localization.revision)
                }
                }

                row("editor.contrast") {
                HStack {
                    Text(L10n.tr("preferences.general.contrast_standard"))
                    Spacer()
                    Picker(
                        L10n.tr("preferences.general.contrast_standard"),
                        selection: Binding(
                            get: { viewModel.preferences.defaultContrastStandard },
                            set: { v in viewModel.mutate { $0.defaultContrastStandard = v } }
                        )
                    ) {
                        ForEach(ContrastStandard.allCases, id: \.self) { std in
                            Text(std.displayName).tag(std)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 180)
                    .id(localization.revision)
                }
                }

                row("editor.snap") {
                Toggle(
                    L10n.tr("preferences.general.snap_to_objects"),
                    isOn: Binding(
                        get: { viewModel.preferences.snapToObjects },
                        set: { v in viewModel.mutate { $0.snapToObjects = v } }
                    )
                )
                }

                row("editor.always_on_top") {
                Toggle(
                    L10n.tr("preferences.general.always_on_top"),
                    isOn: Binding(
                        get: { viewModel.preferences.mainWindowAlwaysOnTop },
                        set: { v in viewModel.mutate { $0.mainWindowAlwaysOnTop = v } }
                    )
                )
                }

                row("editor.larger_window") {
                Toggle(
                    L10n.tr("preferences.general.larger_default_window"),
                    isOn: Binding(
                        get: { viewModel.preferences.largerDefaultWindow },
                        set: { v in viewModel.mutate { $0.largerDefaultWindow = v } }
                    )
                )
                }

                row("general.hide_menu_bar") {
                Toggle(
                    L10n.tr("preferences.general.hide_menu_bar_icon"),
                    isOn: Binding(
                        get: { viewModel.preferences.hideMenuBarIcon },
                        set: { v in viewModel.mutate { $0.hideMenuBarIcon = v } }
                    )
                )
                }

                row("editor.reverse_zoom") {
                Toggle(
                    L10n.tr("preferences.general.reverse_wheel_zoom"),
                    isOn: Binding(
                        get: { viewModel.preferences.reverseMouseWheelZoom },
                        set: { v in viewModel.mutate { $0.reverseMouseWheelZoom = v } }
                    )
                )
                }
            }
            }

            if focus == .general {
            sectionCard(id: "general.ocr", title: L10n.tr("preferences.general.section.ocr"), focusedID: viewModel.focusedPreferenceID) {
                row("general.ocr_language") {
                HStack {
                    Text(L10n.tr("preferences.general.primary_ocr_language"))
                    Spacer()
                    Picker(
                        L10n.tr("preferences.general.primary_ocr_language"),
                        selection: Binding(
                            get: { viewModel.preferences.primaryOCRLanguage },
                            set: { v in viewModel.mutate { $0.primaryOCRLanguage = v } }
                        )
                    ) {
                        ForEach(viewModel.supportedOCRLanguages, id: \.code) { item in
                            Text(item.label).tag(item.code)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 250)
                    .id(localization.revision)
                }
                }

                row("general.ocr_line_breaks") {
                Toggle(
                    L10n.tr("preferences.general.ocr_remove_line_breaks"),
                    isOn: Binding(
                        get: { viewModel.preferences.ocrRemoveLineBreaks },
                        set: { v in viewModel.mutate { $0.ocrRemoveLineBreaks = v } }
                    )
                )
                }
            }
            }
        }
    }

    private var recordingWorkflowSection: some View {
        sectionCard(id: "recording.workflow", title: L10n.tr("preferences.recording.section.workflow"), focusedID: viewModel.focusedPreferenceID) {
            Toggle(L10n.tr("preferences.recording.webcam"), isOn: Binding(
                get: { viewModel.preferences.recordingConfig.enableWebcamPiP },
                set: { value in viewModel.mutate { $0.recordingConfig.enableWebcamPiP = value } }
            ))
            Toggle(L10n.tr("preferences.recording.live_annotation"), isOn: Binding(
                get: { viewModel.preferences.recordingConfig.enableLiveAnnotation },
                set: { value in viewModel.mutate { $0.recordingConfig.enableLiveAnnotation = value } }
            ))
        }
    }

    private var editorWorkflowSection: some View {
        sectionCard(id: "editor.workflow", title: L10n.tr("preferences.editor.section.workflow"), focusedID: viewModel.focusedPreferenceID) {
            Picker(L10n.tr("preferences.editor.window_mode"), selection: Binding<EditorWindowOpenMode>(
                get: { viewModel.preferences.editorWindowMode },
                set: { value in viewModel.mutate { $0.editorWindowMode = value } }
            )) {
                ForEach(EditorWindowOpenMode.allCases, id: \.self) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .id(localization.revision)
            Stepper(
                L10n.tr("preferences.editor.preview_dismiss", Int(viewModel.preferences.quickPreviewAutoDismissSeconds)),
                value: Binding(
                    get: { viewModel.preferences.quickPreviewAutoDismissSeconds },
                    set: { value in viewModel.mutate { $0.quickPreviewAutoDismissSeconds = value } }
                ),
                in: 3...60
            )
            Toggle(L10n.tr("preferences.editor.return_to_select"), isOn: Binding(
                get: { viewModel.preferences.returnToSelectAfterDrawing },
                set: { value in viewModel.mutate { $0.returnToSelectAfterDrawing = value } }
            ))
            Toggle(L10n.tr("preferences.editor.compact_menu"), isOn: Binding(
                get: { viewModel.preferences.compactMenuBarMode },
                set: { value in viewModel.mutate { $0.compactMenuBarMode = value } }
            ))
            Button(L10n.tr("preferences.portability.export")) { exportPreferencesJSON(viewModel) }
            Button(L10n.tr("preferences.portability.import")) { importPreferencesJSON(viewModel) }
        }
    }
}

@MainActor
private func exportPreferencesJSON(_ viewModel: PreferencesViewModel) {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.json]
    panel.nameFieldStringValue = "Jiest-Preferences.json"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    guard let data = try? PreferencesPortability.exportData(from: viewModel.preferences) else { return }
    try? data.write(to: url)
}

@MainActor
private func importPreferencesJSON(_ viewModel: PreferencesViewModel) {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.json]
    panel.allowsMultipleSelection = false
    guard panel.runModal() == .OK, let url = panel.url, let data = try? Data(contentsOf: url) else { return }
    guard let imported = try? PreferencesPortability.importPreferences(from: data, mergingInto: viewModel.preferences) else { return }
    viewModel.mutate { $0 = imported }
}

// MARK: - Tab 2: Save & Export

private struct SaveAndExportPreferencesTab: View {
    @ObservedObject var viewModel: PreferencesViewModel
    @ObservedObject private var localization = LocalizationManager.shared
    @FocusState private var isFilenameTemplateFocused: Bool

    private func row<Content: View>(_ id: String, @ViewBuilder content: () -> Content) -> some View {
        content().preferenceSearchAnchor(id, isFocused: viewModel.focusedPreferenceID == id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionCard(id: "save.destination", title: L10n.tr("preferences.save.section.destination"), focusedID: viewModel.focusedPreferenceID) {
                row("save.folder") {
                HStack(spacing: 8) {
                    Text(L10n.tr("preferences.save.screenshots_folder"))
                    Spacer()
                    Text(viewModel.preferences.saveFolderPath)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 220, alignment: .trailing)
                    Button(L10n.tr("preferences.save.select_folder")) { viewModel.chooseSaveFolder() }
                        .controlSize(.small)
                        .fixedSize()
                    Button {
                        viewModel.revealSaveFolder()
                    } label: {
                        Image(systemName: "folder")
                    }
                    .controlSize(.small)
                    .help(L10n.tr("preferences.save.reveal_in_finder"))
                }
                }

                Divider().opacity(0.5)

                row("save.filename_template") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(L10n.tr("preferences.save.filename_template"))
                        Spacer()
                        Button(L10n.tr("preferences.save.reset_default")) {
                            viewModel.resetFilenameTemplate()
                        }
                        .controlSize(.mini)
                        .buttonStyle(.link)
                        .fixedSize()
                    }

                    TextField(
                        FilenameTemplateEngine.defaultTemplate,
                        text: Binding(
                            get: { viewModel.preferences.filenameTemplate },
                            set: { val in viewModel.mutate { $0.filenameTemplate = val } }
                        )
                    )
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .focused($isFilenameTemplateFocused)
                    .onReceive(NotificationCenter.default.publisher(for: .jiestPreferencesDidResignTextFocus)) { _ in
                        isFilenameTemplateFocused = false
                    }

                    HStack(spacing: 6) {
                        Text(L10n.tr("preferences.save.preview"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Text(viewModel.filenameLivePreview)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Color.accentColor)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    // Clickable Token Chips (%Y %m %d %H %M %S %Q %n %t %w %h)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 80), spacing: 5)], spacing: 5) {
                        ForEach(PreferencesViewModel.templateTokens, id: \.token) { item in
                            Button {
                                viewModel.appendFilenameToken(item.token)
                            } label: {
                                HStack(spacing: 3) {
                                    Text(item.token)
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    Text(item.label)
                                        .font(.system(size: 9.5))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 3)
                                .padding(.horizontal, 4)
                                .background(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .fill(Color.primary.opacity(0.06))
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                }
            }

            sectionCard(id: "save.format", title: L10n.tr("preferences.save.section.format"), focusedID: viewModel.focusedPreferenceID) {
                row("save.format") {
                HStack {
                    Text(L10n.tr("preferences.save.image_format"))
                    Spacer()
                    Picker(
                        L10n.tr("preferences.save.image_format"),
                        selection: Binding(
                            get: { viewModel.preferences.saveFormat },
                            set: { fmt in viewModel.mutate { $0.saveFormat = fmt } }
                        )
                    ) {
                        ForEach(ImageExportFormat.allCases, id: \.self) { fmt in
                            Text(fmt.displayName).tag(fmt)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 190)
                    .id(localization.revision)
                }
                }

                if viewModel.preferences.saveFormat.supportsLossyQuality {
                    row("save.quality") {
                    HStack {
                        Text(L10n.tr("preferences.save.lossy_quality"))
                        Spacer()
                        Slider(
                            value: Binding(
                                get: { viewModel.preferences.lossyQuality },
                                set: { q in viewModel.mutate { $0.lossyQuality = q } }
                            ),
                            in: 0.5...1.0,
                            step: 0.05
                        )
                        .frame(width: 170)
                        Text("\(Int((viewModel.preferences.lossyQuality * 100).rounded()))%")
                            .font(.system(size: 11, design: .monospaced))
                            .frame(width: 38, alignment: .trailing)
                    }
                    }
                }

                row("save.downscale") {
                Toggle(
                    L10n.tr("preferences.save.downscale_retina"),
                    isOn: Binding(
                        get: { viewModel.preferences.downscaleRetinaTo1x },
                        set: { v in viewModel.mutate { $0.downscaleRetinaTo1x = v } }
                    )
                )
                }

                Divider().opacity(0.5)

                row("save.sidecar") {
                Toggle(
                    L10n.tr("preferences.index.save_sidecar"),
                    isOn: Binding(
                        get: { viewModel.preferences.saveEditableSidecar },
                        set: { v in viewModel.mutate { $0.saveEditableSidecar = v } }
                    )
                )
                }
            }

            sectionCard(id: "save.index", title: L10n.tr("preferences.index.section.title"), focusedID: viewModel.focusedPreferenceID) {
                row("save.index.background") {
                Toggle(
                    L10n.tr("preferences.index.enable_background"),
                    isOn: Binding(
                        get: { viewModel.preferences.enableBackgroundOCRIndexing },
                        set: { v in viewModel.mutate { $0.enableBackgroundOCRIndexing = v } }
                    )
                )
                }

                row("save.index.semantic") {
                Toggle(
                    L10n.tr("preferences.index.enable_semantic_visual"),
                    isOn: Binding(
                        get: { viewModel.preferences.enableSemanticVisualIndexing },
                        set: { v in viewModel.mutate { $0.enableSemanticVisualIndexing = v } }
                    )
                )
                }

                row("save.index.spotlight") {
                Toggle(
                    L10n.tr("preferences.index.enable_spotlight"),
                    isOn: Binding(
                        get: { viewModel.preferences.enableCoreSpotlightIndexing },
                        set: { v in viewModel.mutate { $0.enableCoreSpotlightIndexing = v } }
                    )
                )
                }

                row("save.index.privacy") {
                HStack {
                    Text(L10n.tr("preferences.index.privacy_policy"))
                    Spacer()
                    Picker(
                        L10n.tr("preferences.index.privacy_policy"),
                        selection: Binding(
                            get: { viewModel.preferences.ocrIndexPrivacyPolicy },
                            set: { policy in viewModel.mutate { $0.ocrIndexPrivacyPolicy = policy } }
                        )
                    ) {
                        ForEach(OCRIndexPrivacyPolicy.allCases, id: \.self) { policy in
                            Text(policy.displayName).tag(policy)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 220)
                    .id(localization.revision)
                }
                }

                labeledTextField(
                    L10n.tr("preferences.index.excluded_bundles"),
                    placeholder: "com.1password.1password, com.apple.Passwords",
                    text: Binding(
                        get: { viewModel.excludedBundleIDsText },
                        set: { viewModel.excludedBundleIDsText = $0 }
                    ),
                    anchorID: "save.index.excluded_bundles"
                )

                Divider().opacity(0.5)

                let stats = viewModel.libraryIndexStats
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 12) {
                        Text(L10n.tr("preferences.index.stats_summary", stats.indexedCount, stats.totalRecords, stats.vectorCount))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(ByteCountFormatter.string(fromByteCount: stats.databaseSizeBytes, countStyle: .file))
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    }
                    if stats.pendingCount > 0 || stats.failedCount > 0 || stats.skippedPrivacyCount > 0 {
                        Text(L10n.tr("preferences.index.queue_stats", stats.pendingCount, stats.skippedPrivacyCount, stats.failedCount))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(stats.failedCount > 0 ? Color.orange : Color.secondary)
                    }
                }

                HStack(spacing: 8) {
                    row("save.index.rebuild_incremental") {
                    Button {
                        viewModel.rebuildOCRIndex(incremental: true)
                    } label: {
                        HStack(spacing: 5) {
                            if viewModel.isRebuildingOCRIndex {
                                ProgressView().controlSize(.small).scaleEffect(0.75)
                            }
                            Text(L10n.tr("preferences.index.rebuild_incremental"))
                        }
                    }
                    .disabled(viewModel.isRebuildingOCRIndex)
                    .controlSize(.small)
                    .fixedSize()
                    }

                    row("save.index.rebuild_full") {
                    Button(L10n.tr("preferences.index.rebuild_full")) {
                        viewModel.rebuildOCRIndex(incremental: false)
                    }
                    .disabled(viewModel.isRebuildingOCRIndex)
                    .controlSize(.small)
                    .fixedSize()
                    }

                    if viewModel.isRebuildingOCRIndex {
                        Button(L10n.tr("common.cancel")) {
                            viewModel.cancelOCRRebuild()
                        }
                        .controlSize(.small)
                        .fixedSize()
                    } else {
                        row("save.index.clear") {
                        Button(L10n.tr("preferences.index.clear"), role: .destructive) {
                            let alert = NSAlert()
                            alert.alertStyle = .warning
                            alert.messageText = L10n.tr("preferences.index.clear")
                            alert.informativeText = L10n.tr("preferences.index.stats_summary", stats.indexedCount, stats.totalRecords, stats.vectorCount)
                            let confirmButton = alert.addButton(withTitle: L10n.tr("preferences.index.clear"))
                            confirmButton.hasDestructiveAction = true
                            alert.addButton(withTitle: L10n.tr("common.cancel"))
                            if alert.runModal() == .alertFirstButtonReturn {
                                viewModel.clearLibraryIndex()
                            }
                        }
                        .controlSize(.small)
                        .fixedSize()
                        }
                    }

                    if let progress = viewModel.ocrRebuildProgressText {
                        Text(progress)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                }
            }

            sectionCard(id: "cloud.upload", title: L10n.tr("preferences.cloud.section.title"), focusedID: viewModel.focusedPreferenceID) {
                row("cloud.provider") {
                HStack {
                    Text(L10n.tr("preferences.cloud.provider"))
                    Spacer()
                    Picker(
                        L10n.tr("preferences.cloud.provider"),
                        selection: Binding(
                            get: { viewModel.preferences.cloudUploadConfig.activeProvider },
                            set: { provider in
                                viewModel.mutate { $0.cloudUploadConfig.activeProvider = provider }
                            }
                        )
                    ) {
                        ForEach(UploadProviderKind.allCases, id: \.self) { provider in
                            Text(provider.displayName).tag(provider)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 220)
                    .id(localization.revision)
                }
                }

                row("cloud.copy_template") {
                HStack {
                    Text(L10n.tr("preferences.cloud.copy_template"))
                    Spacer()
                    Picker(
                        L10n.tr("preferences.cloud.copy_template"),
                        selection: Binding(
                            get: { viewModel.preferences.cloudUploadConfig.copyTemplate },
                            set: { tpl in viewModel.mutate { $0.cloudUploadConfig.copyTemplate = tpl } }
                        )
                    ) {
                        ForEach(UploadCopyTemplate.allCases, id: \.self) { tpl in
                            Text(tpl.displayName).tag(tpl)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 220)
                    .id(localization.revision)
                }
                }

                if viewModel.preferences.cloudUploadConfig.copyTemplate == .custom {
                    labeledTextField(
                        L10n.tr("preferences.cloud.custom_template"),
                        placeholder: "![{alt}]({url})",
                        text: Binding(
                            get: { viewModel.preferences.cloudUploadConfig.customCopyTemplate },
                            set: { v in viewModel.mutate { $0.cloudUploadConfig.customCopyTemplate = v } }
                        ),
                        anchorID: "cloud.custom_template"
                    )
                }

                Divider().opacity(0.5)

                switch viewModel.preferences.cloudUploadConfig.activeProvider {
                case .s3Compatible, .cloudflareR2:
                    row("cloud.s3.enable") {
                    Toggle(
                        L10n.tr("preferences.save.s3_enable"),
                        isOn: Binding(
                            get: { viewModel.preferences.s3UploadConfig.isEnabled },
                            set: { v in
                                viewModel.mutate {
                                    $0.s3UploadConfig.isEnabled = v
                                    $0.cloudUploadConfig.s3Config.isEnabled = v
                                }
                            }
                        )
                    )
                    }

                    Group {
                        labeledTextField(
                            L10n.tr("preferences.save.s3_endpoint"),
                            placeholder: "https://s3.amazonaws.com",
                            text: Binding(
                                get: { viewModel.preferences.s3UploadConfig.endpointURL },
                                set: { v in
                                    viewModel.mutate {
                                        $0.s3UploadConfig.endpointURL = v
                                        $0.cloudUploadConfig.s3Config.endpointURL = v
                                    }
                                }
                            ),
                            anchorID: "cloud.s3.endpoint"
                        )
                        labeledTextField(
                            L10n.tr("preferences.save.s3_region"),
                            placeholder: "us-east-1",
                            text: Binding(
                                get: { viewModel.preferences.s3UploadConfig.region },
                                set: { v in
                                    viewModel.mutate {
                                        $0.s3UploadConfig.region = v
                                        $0.cloudUploadConfig.s3Config.region = v
                                    }
                                }
                            ),
                            anchorID: "cloud.s3.region"
                        )
                        labeledTextField(
                            L10n.tr("preferences.save.s3_bucket"),
                            placeholder: "my-screenshots",
                            text: Binding(
                                get: { viewModel.preferences.s3UploadConfig.bucket },
                                set: { v in
                                    viewModel.mutate {
                                        $0.s3UploadConfig.bucket = v
                                        $0.cloudUploadConfig.s3Config.bucket = v
                                    }
                                }
                            ),
                            anchorID: "cloud.s3.bucket"
                        )
                        labeledTextField(
                            L10n.tr("preferences.save.s3_access_key"),
                            placeholder: "AKIA...",
                            text: Binding(
                                get: { viewModel.preferences.s3UploadConfig.accessKeyID },
                                set: { v in
                                    viewModel.mutate {
                                        $0.s3UploadConfig.accessKeyID = v
                                        $0.cloudUploadConfig.s3Config.accessKeyID = v
                                    }
                                }
                            ),
                            anchorID: "cloud.s3.access_key"
                        )

                        row("cloud.s3.secret") {
                        HStack {
                            Text(L10n.tr("preferences.save.s3_secret_key"))
                                .frame(width: 145, alignment: .leading)
                            SecureField(L10n.tr("preferences.save.s3_secret_placeholder"), text: $viewModel.s3SecretAccessKey)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit { viewModel.saveS3SecretToKeychain() }
                            Button(L10n.tr("common.save")) {
                                viewModel.saveS3SecretToKeychain()
                            }
                            .controlSize(.small)
                            .fixedSize()
                        }
                        }

                        labeledTextField(
                            L10n.tr("preferences.save.s3_key_prefix"),
                            placeholder: "captures/",
                            text: Binding(
                                get: { viewModel.preferences.s3UploadConfig.keyPrefix },
                                set: { v in
                                    viewModel.mutate {
                                        $0.s3UploadConfig.keyPrefix = v
                                        $0.cloudUploadConfig.s3Config.keyPrefix = v
                                    }
                                }
                            ),
                            anchorID: "cloud.s3.prefix"
                        )
                        labeledTextField(
                            L10n.tr("preferences.save.s3_public_base_url"),
                            placeholder: "https://cdn.example.com",
                            text: Binding(
                                get: { viewModel.preferences.s3UploadConfig.customPublicBaseURL },
                                set: { v in
                                    viewModel.mutate {
                                        $0.s3UploadConfig.customPublicBaseURL = v
                                        $0.cloudUploadConfig.s3Config.customPublicBaseURL = v
                                    }
                                }
                            ),
                            anchorID: "cloud.s3.public_url"
                        )
                    }
                    .disabled(!viewModel.preferences.s3UploadConfig.isEnabled)
                    .opacity(viewModel.preferences.s3UploadConfig.isEnabled ? 1.0 : 0.55)

                    row("cloud.s3.test") {
                    HStack {
                        Button {
                            viewModel.testS3Connection()
                        } label: {
                            HStack(spacing: 6) {
                                if viewModel.isTestingS3 {
                                    ProgressView().controlSize(.small).scaleEffect(0.75)
                                }
                                Text(L10n.tr("preferences.save.s3_test_connection"))
                            }
                        }
                        .disabled(!viewModel.preferences.s3UploadConfig.isEnabled || viewModel.isTestingS3)
                        .controlSize(.small)
                        .fixedSize()

                        if let status = viewModel.s3StatusMessage {
                            Text(status)
                                .font(.system(size: 11))
                                .foregroundStyle(viewModel.s3StatusIsError ? Color.red : Color.green)
                                .lineLimit(2)
                        }
                        Spacer()
                    }
                    }

                case .githubRepo:
                    labeledTextField(
                        "GitHub Owner",
                        placeholder: "username-or-org",
                        text: Binding(
                            get: { viewModel.preferences.cloudUploadConfig.githubConfig.owner },
                            set: { v in viewModel.mutate { $0.cloudUploadConfig.githubConfig.owner = v } }
                        ),
                        anchorID: "cloud.github.owner"
                    )
                    labeledTextField(
                        "Repository",
                        placeholder: "screenshots",
                        text: Binding(
                            get: { viewModel.preferences.cloudUploadConfig.githubConfig.repository },
                            set: { v in viewModel.mutate { $0.cloudUploadConfig.githubConfig.repository = v } }
                        ),
                        anchorID: "cloud.github.repository"
                    )
                    labeledTextField(
                        "Branch",
                        placeholder: "main",
                        text: Binding(
                            get: { viewModel.preferences.cloudUploadConfig.githubConfig.branch },
                            set: { v in viewModel.mutate { $0.cloudUploadConfig.githubConfig.branch = v } }
                        ),
                        anchorID: "cloud.github.branch"
                    )
                    labeledTextField(
                        L10n.tr("preferences.cloud.github_path_prefix"),
                        placeholder: "screenshots/",
                        text: Binding(
                            get: { viewModel.preferences.cloudUploadConfig.githubConfig.pathPrefix },
                            set: { v in viewModel.mutate { $0.cloudUploadConfig.githubConfig.pathPrefix = v } }
                        ),
                        anchorID: "cloud.github.prefix"
                    )
                    labeledTextField(
                        L10n.tr("preferences.cloud.github_custom_cdn"),
                        placeholder: "https://cdn.jsdelivr.net/gh/...",
                        text: Binding(
                            get: { viewModel.preferences.cloudUploadConfig.githubConfig.customCDNBaseURL },
                            set: { v in viewModel.mutate { $0.cloudUploadConfig.githubConfig.customCDNBaseURL = v } }
                        ),
                        anchorID: "cloud.github.cdn"
                    )
                    row("cloud.github.token") {
                    HStack {
                        Text("Personal Access Token")
                            .frame(width: 145, alignment: .leading)
                        SecureField("ghp_...", text: $viewModel.githubToken)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { viewModel.saveGitHubToken() }
                        Button(L10n.tr("common.save")) {
                            viewModel.saveGitHubToken()
                        }
                        .controlSize(.small)
                        .fixedSize()
                    }
                    }
                    if let status = viewModel.s3StatusMessage {
                        Text(status)
                            .font(.system(size: 11))
                            .foregroundStyle(viewModel.s3StatusIsError ? Color.red : Color.green)
                            .lineLimit(2)
                    }

                case .customWebhook:
                    labeledTextField(
                        "Endpoint URL",
                        placeholder: "https://api.example.com/upload",
                        text: Binding(
                            get: { viewModel.preferences.cloudUploadConfig.webhookConfig.endpointURL },
                            set: { v in viewModel.mutate { $0.cloudUploadConfig.webhookConfig.endpointURL = v } }
                        ),
                        anchorID: "cloud.webhook.endpoint"
                    )
                    labeledTextField(
                        "HTTP Method",
                        placeholder: "POST",
                        text: Binding(
                            get: { viewModel.preferences.cloudUploadConfig.webhookConfig.httpMethod },
                            set: { v in viewModel.mutate { $0.cloudUploadConfig.webhookConfig.httpMethod = v } }
                        ),
                        anchorID: "cloud.webhook.method"
                    )
                    labeledTextField(
                        L10n.tr("preferences.cloud.webhook_file_field"),
                        placeholder: "file",
                        text: Binding(
                            get: { viewModel.preferences.cloudUploadConfig.webhookConfig.fileFieldName },
                            set: { v in viewModel.mutate { $0.cloudUploadConfig.webhookConfig.fileFieldName = v } }
                        ),
                        anchorID: "cloud.webhook.field"
                    )
                    labeledTextField(
                        "Authorization Header",
                        placeholder: "Bearer ...",
                        text: Binding(
                            get: { viewModel.preferences.cloudUploadConfig.webhookConfig.authorizationHeader },
                            set: { v in viewModel.mutate { $0.cloudUploadConfig.webhookConfig.authorizationHeader = v } }
                        ),
                        anchorID: "cloud.webhook.authorization"
                    )
                    labeledTextField(
                        L10n.tr("preferences.cloud.webhook_response_json_path"),
                        placeholder: "data.url",
                        text: Binding(
                            get: { viewModel.preferences.cloudUploadConfig.webhookConfig.responseURLJSONPath },
                            set: { v in viewModel.mutate { $0.cloudUploadConfig.webhookConfig.responseURLJSONPath = v } }
                        ),
                        anchorID: "cloud.webhook.json_path"
                    )
                }
            }
        }
        .onAppear {
            viewModel.loadS3SecretFromKeychain()
        viewModel.loadGitHubTokenFromKeychain()
            viewModel.refreshIndexStats()
        }
    }

    private func labeledTextField(
        _ label: String,
        placeholder: String,
        text: Binding<String>,
        anchorID: String
    ) -> some View {
        HStack {
            Text(label)
                .frame(width: 145, alignment: .leading)
            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
        }
        .preferenceSearchAnchor(anchorID, isFocused: viewModel.focusedPreferenceID == anchorID)
    }
}

// MARK: - Tab 3: Hotkeys

private struct HotkeysPreferencesTab: View {
    @ObservedObject var viewModel: PreferencesViewModel
    @ObservedObject private var localization = LocalizationManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let banner = viewModel.unbindBanner {
                unbindStatusBanner(banner)
            }

            macOSScreenshotTakeoverCard

            sectionCard(id: "hotkeys.global", title: L10n.tr("preferences.hotkeys.section.global"), focusedID: viewModel.focusedPreferenceID) {
                VStack(spacing: 10) {
                    ForEach(HotkeyAction.allCases, id: \.self) { action in
                        hotkeyActionRow(for: action)

                        if action != HotkeyAction.allCases.last {
                            Divider().opacity(0.4)
                        }
                    }
                }

                HStack {
                    Button {
                        viewModel.reRegisterHotkeys()
                    } label: {
                        Label(L10n.tr("preferences.hotkeys.recheck_all"), systemImage: "arrow.clockwise")
                    }
                    .controlSize(.small)
                    .fixedSize()
                    .preferenceSearchAnchor("hotkeys.reregister", isFocused: viewModel.focusedPreferenceID == "hotkeys.reregister")

                    Spacer()

                    Button(L10n.tr("preferences.hotkeys.restore_defaults")) {
                        viewModel.restoreDefaultHotkeys()
                    }
                    .controlSize(.small)
                    .fixedSize()
                    .preferenceSearchAnchor("hotkeys.restore_defaults", isFocused: viewModel.focusedPreferenceID == "hotkeys.restore_defaults")

                    Button(L10n.tr("preferences.hotkeys.clear_all")) {
                        viewModel.resetAllHotkeys()
                    }
                    .controlSize(.small)
                    .fixedSize()
                    .preferenceSearchAnchor("hotkeys.clear_all", isFocused: viewModel.focusedPreferenceID == "hotkeys.clear_all")
                }
                .padding(.top, 4)
            }
        }
        .onAppear {
            viewModel.refreshHotkeyDiagnostics()
        }
    }

    // MARK: - Unbind Feedback & Undo Banner

    private func unbindStatusBanner(_ banner: HotkeyUnbindBanner) -> some View {
        let tint: Color = banner.isError ? .orange : .green
        return HStack(spacing: 10) {
            Image(systemName: banner.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(tint)

            Text(banner.message)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            if let restoreID = banner.restorableSymbolicHotKeyID {
                Button(L10n.tr("preferences.hotkeys.restore_system")) {
                    Task {
                        await viewModel.restoreSystemShortcut(
                            symbolicHotKeyID: restoreID,
                            name: banner.restorableShortcutName
                        )
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .lineLimit(1)
                .fixedSize()
                .layoutPriority(1)
                .disabled(viewModel.isPerformingUnbind)
            }

            Button {
                viewModel.unbindBanner = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(L10n.tr("preferences.hotkeys.dismiss_banner_help"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: BSTheme.cornerRadiusMedium, style: .continuous)
                .fill(tint.opacity(0.11))
        )
        .overlay(
            RoundedRectangle(cornerRadius: BSTheme.cornerRadiusMedium, style: .continuous)
                .strokeBorder(tint.opacity(0.32), lineWidth: 1)
        )
    }

    // MARK: - Quick Takeover Card for macOS Default Screenshot Shortcuts

    private var macOSScreenshotTakeoverCard: some View {
        sectionCard(id: "hotkeys.takeover", title: L10n.tr("preferences.hotkeys.takeover.title"), focusedID: viewModel.focusedPreferenceID) {
            HStack(alignment: .center, spacing: 8) {
                Text(L10n.tr("preferences.hotkeys.takeover.description"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 8)

                Button {
                    viewModel.refreshHotkeyDiagnostics()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(L10n.tr("preferences.hotkeys.takeover.refresh_help"))

                Button(L10n.tr("preferences.hotkeys.open_system_settings")) {
                    viewModel.openSystemKeyboardShortcutsSettings()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
            }

            if !viewModel.macOSScreenshotPresets.isEmpty {
                Divider().opacity(0.45)

                VStack(spacing: 7) {
                    ForEach(viewModel.macOSScreenshotPresets) { preset in
                        macOSScreenshotPresetRow(preset)

                        if preset.id != viewModel.macOSScreenshotPresets.last?.id {
                            Divider().opacity(0.3)
                        }
                    }
                }
            }
        }
    }

    private func macOSScreenshotPresetRow(_ preset: MacOSScreenshotPresetStatus) -> some View {
        let isAlreadyBoundHere = viewModel.preferences.hotkeys[preset.suggestedAction] == preset.combo
        return HStack(alignment: .center, spacing: 10) {
            KeycapComboBadge(combo: preset.combo, compact: true)
                .frame(width: 102, alignment: .leading)

            VStack(alignment: .leading, spacing: 2) {
                Text(preset.name)
                    .font(.system(size: 11.5, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
                Text(L10n.tr("preferences.hotkeys.suggested_binding", preset.suggestedAction.displayName))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                if preset.isSystemEnabled {
                    Text(L10n.tr("preferences.hotkeys.status.system_occupied"))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.orange.opacity(0.14)))
                        .fixedSize()

                    Button(L10n.tr("preferences.hotkeys.action.take_over")) {
                        Task {
                            await viewModel.takeOverMacOSScreenshotPreset(preset)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    .lineLimit(1)
                    .fixedSize()
                    .disabled(viewModel.isPerformingUnbind)
                    .help(L10n.tr("preferences.hotkeys.action.take_over_help"))

                    if let conflict = preset.conflict {
                        Button(L10n.tr("preferences.hotkeys.action.unbind_guide")) {
                            viewModel.openConflictGuide(for: preset.suggestedAction, conflict: conflict)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .lineLimit(1)
                        .fixedSize()
                    }
                } else if isAlreadyBoundHere {
                    Label(L10n.tr("preferences.hotkeys.status.taken_over"), systemImage: "checkmark.circle.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.green)
                        .lineLimit(1)
                        .fixedSize()
                } else {
                    Text(L10n.tr("preferences.hotkeys.status.system_released"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()

                    Button(L10n.tr("preferences.hotkeys.action.bind_now")) {
                        Task {
                            await viewModel.takeOverMacOSScreenshotPreset(preset)
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .lineLimit(1)
                    .fixedSize()
                }
            }
            .fixedSize()
            .layoutPriority(1)
        }
    }

    // MARK: - Single Hotkey Action Row + Inline Conflict Diagnostic Strip

    private func hotkeyActionRow(for action: HotkeyAction) -> some View {
        let conflict = viewModel.primaryConflict(for: action)
        let isPending = viewModel.isPendingConflict(for: action)
        let status = viewModel.registrationStatus(for: action)
        let isRegistered: Bool = {
            if case .registered = status { return true }
            return false
        }()

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(action.displayName)
                        .font(.system(size: 12.5))
                    if action == .captureArea {
                        Text(L10n.tr("preferences.hotkeys.capture_area_hint"))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 8)

                ShortcutRecorderPill(
                    combo: viewModel.preferences.hotkeys[action],
                    pendingCombo: isPending ? conflict?.combo : nil,
                    conflictDescription: conflict.map { viewModel.conciseConflictLabel(for: $0) }
                        ?? viewModel.conflictDescription(for: action),
                    hasConflict: conflict != nil || viewModel.registrationFailureMessage(for: action) != nil,
                    isRegistered: isRegistered
                ) { newCombo in
                    viewModel.attemptAssignHotkey(newCombo, for: action)
                }

                ShortcutComboPickerButton(
                    actionName: action.displayName,
                    currentCombo: viewModel.preferences.hotkeys[action]
                ) { pickedCombo in
                    viewModel.attemptAssignHotkey(pickedCombo, for: action)
                }
            }

            if let conflict {
                inlineConflictCallout(for: action, conflict: conflict, isPending: isPending)
            } else if let failureMessage = viewModel.registrationFailureMessage(for: action) {
                inlineFailureCallout(for: action, message: failureMessage)
            }
        }
        .preferenceSearchAnchor("hotkey.\(action.rawValue)", isFocused: viewModel.focusedPreferenceID == "hotkey.\(action.rawValue)")
    }

    private func inlineConflictCallout(
        for action: HotkeyAction,
        conflict: HotkeyConflict,
        isPending: Bool
    ) -> some View {
        let tint: Color = {
            if case .externalApp = conflict.source { return .red }
            return .orange
        }()

        return HStack(alignment: .center, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(tint)

            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    if isPending {
                        Text(conflict.combo.displayString)
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(RoundedRectangle(cornerRadius: 4).fill(tint.opacity(0.18)))
                            .fixedSize()
                    }
                    Text(viewModel.conciseConflictLabel(for: conflict))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if case let .macOSSystemShortcut(_, _, _, settingsPath) = conflict.source, !settingsPath.isEmpty {
                    Text(settingsPath)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 5) {
                switch conflict.source {
                case .internalAction:
                    Button(L10n.tr("preferences.hotkeys.action.unbind_replace")) {
                        viewModel.resolveInternalConflictAndAssign(action: action, conflict: conflict)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    .lineLimit(1)
                    .fixedSize()

                    Button(L10n.tr("preferences.hotkeys.action.unbind_guide")) {
                        viewModel.openConflictGuide(for: action, conflict: conflict)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .lineLimit(1)
                    .fixedSize()

                case .macOSSystemShortcut:
                    if conflict.canAutoUnbind {
                        Button(L10n.tr("preferences.hotkeys.action.unbind_system")) {
                            Task {
                                await viewModel.unbindSystemConflictAndAssign(conflict: conflict, for: action)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                        .lineLimit(1)
                        .fixedSize()
                        .disabled(viewModel.isPerformingUnbind)
                    }

                    Button(L10n.tr("preferences.hotkeys.action.unbind_guide")) {
                        viewModel.openConflictGuide(for: action, conflict: conflict)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .lineLimit(1)
                    .fixedSize()

                case .externalApp:
                    Button(L10n.tr("preferences.hotkeys.action.unbind_guide")) {
                        viewModel.openConflictGuide(for: action, conflict: conflict)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    .lineLimit(1)
                    .fixedSize()

                    Button(L10n.tr("preferences.hotkeys.open_system_settings")) {
                        viewModel.openSystemKeyboardShortcutsSettings(url: conflict.systemSettingsURL)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .lineLimit(1)
                    .fixedSize()

                    Button(L10n.tr("preferences.hotkeys.action.recheck")) {
                        viewModel.recheckConflictAndRetry(for: action, targetCombo: conflict.combo)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .lineLimit(1)
                    .fixedSize()
                }

                if isPending {
                    Button {
                        viewModel.cancelPendingConflict(for: action)
                    } label: {
                        Text(L10n.tr("common.cancel"))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 3)
                            .lineLimit(1)
                            .fixedSize()
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .fixedSize()
            .layoutPriority(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall + 1, style: .continuous)
                .fill(tint.opacity(0.09))
        )
        .overlay(
            RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall + 1, style: .continuous)
                .strokeBorder(tint.opacity(0.30), lineWidth: 1)
        )
    }

    private func inlineFailureCallout(for action: HotkeyAction, message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "xmark.octagon.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(.red)
            Text(message)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button(L10n.tr("preferences.hotkeys.action.recheck")) {
                viewModel.recheckConflictAndRetry(for: action)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .fixedSize()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall + 1, style: .continuous)
                .fill(Color.red.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall + 1, style: .continuous)
                .strokeBorder(Color.red.opacity(0.28), lineWidth: 1)
        )
    }
}

// MARK: - Advanced

private struct AdvancedPreferencesTab: View {
    @ObservedObject var viewModel: PreferencesViewModel
    @ObservedObject private var localization = LocalizationManager.shared

    private func row<Content: View>(_ id: String, @ViewBuilder content: () -> Content) -> some View {
        content().preferenceSearchAnchor(id, isFocused: viewModel.focusedPreferenceID == id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionCard(id: "advanced.scrolling", title: L10n.tr("preferences.advanced.section.scrolling"), focusedID: viewModel.focusedPreferenceID) {
                row("advanced.scroll.speed") {
                HStack {
                    Text(L10n.tr("preferences.advanced.scrolling_speed"))
                    Spacer()
                    Slider(
                        value: Binding(
                            get: { Double(viewModel.preferences.scrollingSpeedLevel) },
                            set: { val in viewModel.mutate { $0.scrollingSpeedLevel = Int(val.rounded()) } }
                        ),
                        in: 0...3,
                        step: 1
                    )
                    .frame(width: 160)
                    Text(scrollSpeedLabel(viewModel.preferences.scrollingSpeedLevel))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 64, alignment: .trailing)
                }
                }

                row("advanced.scroll.max_height") {
                HStack {
                    Text(L10n.tr("preferences.advanced.max_height"))
                    Spacer()
                    TextField(
                        "20000",
                        value: Binding(
                            get: { viewModel.preferences.scrollingMaxHeight },
                            set: { v in viewModel.mutate { $0.scrollingMaxHeight = max(500, v) } }
                        ),
                        format: .number
                    )
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 100)
                    .font(.system(size: 12, design: .monospaced))
                }
                }

                row("advanced.scroll.manual") {
                Toggle(
                    L10n.tr("preferences.advanced.manual_scrolling"),
                    isOn: Binding(
                        get: { viewModel.preferences.manualScrollingMode },
                        set: { v in viewModel.mutate { $0.manualScrollingMode = v } }
                    )
                )
                }

                row("advanced.scroll.reverse") {
                Toggle(
                    L10n.tr("preferences.advanced.reverse_scrolling_direction"),
                    isOn: Binding(
                        get: { viewModel.preferences.reverseScrollingCaptureDirection },
                        set: { v in viewModel.mutate { $0.reverseScrollingCaptureDirection = v } }
                    )
                )
                }
            }

            sectionCard(id: "advanced.window_bg", title: L10n.tr("preferences.advanced.section.window_bg"), focusedID: viewModel.focusedPreferenceID) {
                HStack(spacing: 8) {
                    ForEach(PreferencesViewModel.WindowBackgroundKind.allCases) { kind in
                        let isSelected = viewModel.selectedWindowBackgroundKind == kind
                        Button {
                            viewModel.selectWindowBackgroundKind(kind)
                        } label: {
                            VStack(spacing: 6) {
                                Image(systemName: kind.symbolName)
                                    .font(.system(size: 18))
                                Text(kind.displayName)
                                    .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(
                                RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall + 2, style: .continuous)
                                    .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.05))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall + 2, style: .continuous)
                                    .strokeBorder(isSelected ? Color.accentColor : Color.primary.opacity(0.12), lineWidth: isSelected ? 1.5 : 1)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall + 2, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .preferenceSearchAnchor(
                            "advanced.window_bg.\(kind.rawValue)",
                            isFocused: viewModel.focusedPreferenceID == "advanced.window_bg.\(kind.rawValue)"
                        )
                    }
                }

                if viewModel.selectedWindowBackgroundKind == .solidColor {
                    row("advanced.window_bg.hex") {
                    HStack(spacing: 8) {
                        Text(L10n.tr("preferences.advanced.solid_hex"))
                        Spacer()
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill((BSColor(hex: viewModel.preferences.windowSolidBackgroundHex) ?? .defaultWindowSolidGray).swiftUIColor)
                            .frame(width: 22, height: 22)
                            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.primary.opacity(0.2), lineWidth: 1))
                        TextField(
                            "#C4C6C8",
                            text: Binding(
                                get: { viewModel.preferences.windowSolidBackgroundHex },
                                set: { viewModel.updateWindowSolidHex($0) }
                            )
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(width: 105)
                    }
                    .padding(.top, 4)
                    }
                }
            }

            sectionCard(id: "advanced.url_api", title: L10n.tr("preferences.advanced.section.url_api"), focusedID: viewModel.focusedPreferenceID) {
                row("advanced.deeplink.enable") {
                Toggle(
                    L10n.tr("preferences.advanced.enable_deeplinks"),
                    isOn: Binding(
                        get: { viewModel.preferences.enableDeeplinks },
                        set: { v in viewModel.mutate { $0.enableDeeplinks = v } }
                    )
                )
                }

                VStack(alignment: .leading, spacing: 5) {
                    ForEach(PreferencesViewModel.deeplinkExamples, id: \.url) { item in
                        HStack {
                            Text(item.title)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .frame(width: 170, alignment: .leading)
                            Text(item.url)
                                .font(.system(size: 10.5, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button {
                                viewModel.copyDeeplinkExample(item.url)
                            } label: {
                                Image(systemName: "doc.on.doc")
                                    .font(.system(size: 10.5))
                                    .frame(width: 22, height: 22)
                                    .contentShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .help(L10n.tr("preferences.advanced.copy_url_help"))
                        }
                        .preferenceSearchAnchor(
                            PreferencesSearchCatalog.deeplinkAnchorID(for: item.url),
                            isFocused: viewModel.focusedPreferenceID == PreferencesSearchCatalog.deeplinkAnchorID(for: item.url)
                        )
                    }
                }
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall, style: .continuous)
                        .fill(Color.primary.opacity(0.05))
                )
            }

            sectionCard(id: "advanced.automation", title: L10n.tr("preferences.automation.section.title"), focusedID: viewModel.focusedPreferenceID) {
                HStack {
                    Text(L10n.tr("preferences.automation.description"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(L10n.tr("preferences.automation.add_sample_rule")) {
                        viewModel.addDefaultAutomationRule()
                    }
                    .controlSize(.small)
                    .fixedSize()
                }

                if viewModel.automationRules.isEmpty {
                    Text(L10n.tr("preferences.automation.empty"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                } else {
                    VStack(spacing: 6) {
                        ForEach(viewModel.automationRules) { rule in
                            HStack(spacing: 8) {
                                Toggle(
                                    "",
                                    isOn: Binding(
                                        get: { rule.isEnabled },
                                        set: { _ in viewModel.toggleAutomationRule(id: rule.id) }
                                    )
                                )
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.mini)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(rule.name)
                                        .font(.system(size: 12, weight: .medium))
                                    Text(L10n.tr("preferences.automation.action_count", rule.actions.count))
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.secondary)
                                }

                                Spacer()

                                Button(role: .destructive) {
                                    viewModel.deleteAutomationRule(id: rule.id)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 11))
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }
            }

            sectionCard(id: "advanced.history", title: L10n.tr("preferences.advanced.section.history_reset"), focusedID: viewModel.focusedPreferenceID) {
                row("advanced.history_limit") {
                HStack {
                    Text(L10n.tr("preferences.advanced.history_limit"))
                    Spacer()
                    Stepper(
                        value: Binding(
                            get: { viewModel.preferences.sessionHistoryLimit },
                            set: { v in viewModel.mutate { $0.sessionHistoryLimit = max(5, min(100, v)) } }
                        ),
                        in: 5...100,
                        step: 5
                    ) {
                        Text(L10n.tr("preferences.advanced.captures_count", viewModel.preferences.sessionHistoryLimit))
                            .font(.system(size: 12, design: .monospaced))
                    }
                }
                }

                row("advanced.splash") {
                Toggle(
                    L10n.tr("preferences.advanced.dont_show_splash"),
                    isOn: Binding(
                        get: { viewModel.preferences.dontShowSplash },
                        set: { v in viewModel.mutate { $0.dontShowSplash = v } }
                    )
                )
                }

                Divider().opacity(0.5)

                row("advanced.reset") {
                HStack {
                    if viewModel.isConfirmingReset {
                        Text(L10n.tr("preferences.advanced.reset_confirm_prompt"))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.red)
                        Spacer()
                        Button(L10n.tr("common.cancel")) {
                            viewModel.isConfirmingReset = false
                        }
                        .controlSize(.small)
                        .fixedSize()
                        Button(L10n.tr("preferences.advanced.confirm_reset"), role: .destructive) {
                            viewModel.resetAllPreferences()
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .fixedSize()
                    } else {
                        Text(L10n.tr("preferences.advanced.reset_description"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(L10n.tr("preferences.advanced.reset_all"), role: .destructive) {
                            viewModel.isConfirmingReset = true
                        }
                        .controlSize(.small)
                        .fixedSize()
                    }
                }
                }
            }
        }
    }

    private func scrollSpeedLabel(_ level: Int) -> String {
        switch level {
        case 0: return L10n.tr("preferences.advanced.speed.slowest")
        case 1: return L10n.tr("preferences.advanced.speed.slow")
        case 2: return L10n.tr("preferences.advanced.speed.normal")
        default: return L10n.tr("preferences.advanced.speed.fast")
        }
    }
}

// MARK: - Shared Card Section Container

func sectionCard<Content: View>(
    id: String,
    title: String,
    focusedID: String?,
    @ViewBuilder content: () -> Content
) -> some View {
    let isFocused = focusedID == id
    return VStack(alignment: .leading, spacing: 10) {
        Text(title)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.secondary)
        VStack(alignment: .leading, spacing: 10) {
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: BSTheme.cornerRadiusMedium, style: .continuous)
                .fill(isFocused ? Color.accentColor.opacity(0.10) : Color.primary.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: BSTheme.cornerRadiusMedium, style: .continuous)
                .strokeBorder(isFocused ? Color.accentColor.opacity(0.85) : Color.primary.opacity(0.09), lineWidth: isFocused ? 1.5 : 1)
        )
    }
    .id(id)
}
