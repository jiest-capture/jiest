import AppKit
import Combine
import Foundation
import SwiftUI

// MARK: - 4-Tab Preferences Window Controller (`SPEC §13`)

@MainActor
final class PreferencesWindowController: NSWindowController {
    static let defaultContentSize = NSSize(width: 700, height: 590)

    let viewModel: PreferencesViewModel
    private var languageCancellable: AnyCancellable?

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

        let contentRect = NSRect(origin: .zero, size: Self.defaultContentSize)
        let window = NSWindow(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = L10n.tr("preferences.window_title")
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 680, height: 540)

        super.init(window: window)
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
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateLocalizedWindowTitle() {
        window?.title = L10n.tr("preferences.window_title")
    }

    func present(tab: PreferencesTab?) {
        if let tab {
            viewModel.selectedTab = tab
        }
        updateLocalizedWindowTitle()
        viewModel.loadS3SecretFromKeychain()
        viewModel.refreshHotkeyDiagnostics()
        guard !UIRuntimeEnvironment.isUnitTestHost else { return }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

// MARK: - Root 4-Tab View

struct PreferencesRootView: View {
    @ObservedObject var viewModel: PreferencesViewModel
    @ObservedObject private var localization = LocalizationManager.shared

    var body: some View {
        VStack(spacing: 0) {
            // Crisp Native-Style Top Tab Bar (4 Exact Tabs)
            HStack(spacing: 6) {
                ForEach(PreferencesTab.allCases, id: \.self) { tab in
                    PreferencesTabButton(
                        tab: tab,
                        isSelected: viewModel.selectedTab == tab
                    ) {
                        viewModel.selectedTab = tab
                    }
                }
            }
            .padding(.top, 10)
            .padding(.bottom, 10)
            .frame(maxWidth: .infinity)
            .background(BSVisualEffectView(material: .headerView, blendingMode: .withinWindow))

            Divider()

            ScrollView {
                Group {
                    switch viewModel.selectedTab {
                    case .general:
                        GeneralPreferencesTab(viewModel: viewModel)
                    case .saveAndExport:
                        SaveAndExportPreferencesTab(viewModel: viewModel)
                    case .hotkeys:
                        HotkeysPreferencesTab(viewModel: viewModel)
                    case .advanced:
                        AdvancedPreferencesTab(viewModel: viewModel)
                    }
                }
                .padding(20)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .environment(\.locale, localization.resolvedLanguage.locale)
        .sheet(item: $viewModel.activeConflictGuide) { context in
            HotkeyConflictGuideView(viewModel: viewModel, context: context)
        }
    }
}

// MARK: - Top Preferences Tab Tile Button

private struct PreferencesTabButton: View {
    let tab: PreferencesTab
    let isSelected: Bool
    let action: () -> Void

    private var tabShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall + 2, style: .continuous)
    }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: tab.systemImageName)
                    .font(.system(size: 16, weight: isSelected ? .semibold : .regular))
                Text(tab.displayName)
                    .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .frame(minWidth: 104, minHeight: 50, maxHeight: 50)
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

private struct GeneralPreferencesTab: View {
    @ObservedObject var viewModel: PreferencesViewModel
    @ObservedObject private var localization = LocalizationManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionCard(title: L10n.tr("preferences.general.section.startup_capture")) {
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

                Divider().opacity(0.5)

                Toggle(
                    L10n.tr("preferences.general.launch_at_login"),
                    isOn: Binding(
                        get: { viewModel.preferences.launchAtLogin },
                        set: { viewModel.setLaunchAtLogin($0) }
                    )
                )

                Divider().opacity(0.5)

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

                Toggle(
                    L10n.tr("preferences.general.include_cursor"),
                    isOn: Binding(
                        get: { viewModel.preferences.includeCursor },
                        set: { v in viewModel.mutate { $0.includeCursor = v } }
                    )
                )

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

            sectionCard(title: L10n.tr("preferences.general.section.after_capture")) {
                Toggle(
                    L10n.tr("preferences.general.auto_copy_after_capture"),
                    isOn: Binding(
                        get: { viewModel.preferences.afterCaptureActions.contains(.copy) },
                        set: { viewModel.setAfterCaptureFlag(.copy, enabled: $0) }
                    )
                )

                Divider().opacity(0.5)

                HStack(alignment: .center, spacing: 16) {
                    Text(L10n.tr("preferences.general.after_screenshot"))
                    Spacer()
                    Toggle(
                        L10n.tr("preferences.general.after_show"),
                        isOn: Binding(
                            get: { viewModel.preferences.afterCaptureActions.contains(.show) },
                            set: { viewModel.setAfterCaptureFlag(.show, enabled: $0) }
                        )
                    )
                    Toggle(
                        L10n.tr("preferences.general.after_save"),
                        isOn: Binding(
                            get: { viewModel.preferences.afterCaptureActions.contains(.save) },
                            set: { viewModel.setAfterCaptureFlag(.save, enabled: $0) }
                        )
                    )
                }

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

                Divider().opacity(0.5)

                HStack(spacing: 16) {
                    Text(L10n.tr("preferences.general.esc_action"))
                    Spacer()
                    Toggle(
                        L10n.tr("preferences.general.copy_image"),
                        isOn: Binding(
                            get: { viewModel.preferences.escHideCopyImage },
                            set: { v in viewModel.mutate { $0.escHideCopyImage = v } }
                        )
                    )
                    Toggle(
                        L10n.tr("preferences.general.save_image"),
                        isOn: Binding(
                            get: { viewModel.preferences.escHideSaveImage },
                            set: { v in viewModel.mutate { $0.escHideSaveImage = v } }
                        )
                    )
                }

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

            sectionCard(title: L10n.tr("preferences.general.section.editor_appearance")) {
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

                Toggle(
                    L10n.tr("preferences.general.snap_to_objects"),
                    isOn: Binding(
                        get: { viewModel.preferences.snapToObjects },
                        set: { v in viewModel.mutate { $0.snapToObjects = v } }
                    )
                )

                Toggle(
                    L10n.tr("preferences.general.always_on_top"),
                    isOn: Binding(
                        get: { viewModel.preferences.mainWindowAlwaysOnTop },
                        set: { v in viewModel.mutate { $0.mainWindowAlwaysOnTop = v } }
                    )
                )

                Toggle(
                    L10n.tr("preferences.general.larger_default_window"),
                    isOn: Binding(
                        get: { viewModel.preferences.largerDefaultWindow },
                        set: { v in viewModel.mutate { $0.largerDefaultWindow = v } }
                    )
                )

                Toggle(
                    L10n.tr("preferences.general.hide_menu_bar_icon"),
                    isOn: Binding(
                        get: { viewModel.preferences.hideMenuBarIcon },
                        set: { v in viewModel.mutate { $0.hideMenuBarIcon = v } }
                    )
                )

                Toggle(
                    L10n.tr("preferences.general.reverse_wheel_zoom"),
                    isOn: Binding(
                        get: { viewModel.preferences.reverseMouseWheelZoom },
                        set: { v in viewModel.mutate { $0.reverseMouseWheelZoom = v } }
                    )
                )
            }

            sectionCard(title: L10n.tr("preferences.general.section.ocr")) {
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

// MARK: - Tab 2: Save & Export

private struct SaveAndExportPreferencesTab: View {
    @ObservedObject var viewModel: PreferencesViewModel
    @ObservedObject private var localization = LocalizationManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionCard(title: L10n.tr("preferences.save.section.destination")) {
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

                Divider().opacity(0.5)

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

            sectionCard(title: L10n.tr("preferences.save.section.format")) {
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

                if viewModel.preferences.saveFormat.supportsLossyQuality {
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

                Toggle(
                    L10n.tr("preferences.save.downscale_retina"),
                    isOn: Binding(
                        get: { viewModel.preferences.downscaleRetinaTo1x },
                        set: { v in viewModel.mutate { $0.downscaleRetinaTo1x = v } }
                    )
                )
            }

            sectionCard(title: L10n.tr("preferences.save.section.s3")) {
                Toggle(
                    L10n.tr("preferences.save.s3_enable"),
                    isOn: Binding(
                        get: { viewModel.preferences.s3UploadConfig.isEnabled },
                        set: { v in viewModel.mutate { $0.s3UploadConfig.isEnabled = v } }
                    )
                )

                Group {
                    labeledTextField(
                        L10n.tr("preferences.save.s3_endpoint"),
                        placeholder: "https://s3.amazonaws.com",
                        text: Binding(
                            get: { viewModel.preferences.s3UploadConfig.endpointURL },
                            set: { v in viewModel.mutate { $0.s3UploadConfig.endpointURL = v } }
                        )
                    )
                    labeledTextField(
                        L10n.tr("preferences.save.s3_region"),
                        placeholder: "us-east-1",
                        text: Binding(
                            get: { viewModel.preferences.s3UploadConfig.region },
                            set: { v in viewModel.mutate { $0.s3UploadConfig.region = v } }
                        )
                    )
                    labeledTextField(
                        L10n.tr("preferences.save.s3_bucket"),
                        placeholder: "my-screenshots",
                        text: Binding(
                            get: { viewModel.preferences.s3UploadConfig.bucket },
                            set: { v in viewModel.mutate { $0.s3UploadConfig.bucket = v } }
                        )
                    )
                    labeledTextField(
                        L10n.tr("preferences.save.s3_access_key"),
                        placeholder: "AKIA...",
                        text: Binding(
                            get: { viewModel.preferences.s3UploadConfig.accessKeyID },
                            set: { v in viewModel.mutate { $0.s3UploadConfig.accessKeyID = v } }
                        )
                    )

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

                    labeledTextField(
                        L10n.tr("preferences.save.s3_key_prefix"),
                        placeholder: "captures/",
                        text: Binding(
                            get: { viewModel.preferences.s3UploadConfig.keyPrefix },
                            set: { v in viewModel.mutate { $0.s3UploadConfig.keyPrefix = v } }
                        )
                    )
                    labeledTextField(
                        L10n.tr("preferences.save.s3_public_base_url"),
                        placeholder: "https://cdn.example.com",
                        text: Binding(
                            get: { viewModel.preferences.s3UploadConfig.customPublicBaseURL },
                            set: { v in viewModel.mutate { $0.s3UploadConfig.customPublicBaseURL = v } }
                        )
                    )
                }
                .disabled(!viewModel.preferences.s3UploadConfig.isEnabled)
                .opacity(viewModel.preferences.s3UploadConfig.isEnabled ? 1.0 : 0.55)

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
        }
        .onAppear {
            viewModel.loadS3SecretFromKeychain()
        }
    }

    private func labeledTextField(_ label: String, placeholder: String, text: Binding<String>) -> some View {
        HStack {
            Text(label)
                .frame(width: 145, alignment: .leading)
            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
        }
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

            sectionCard(title: L10n.tr("preferences.hotkeys.section.global")) {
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

                    Spacer()

                    Button(L10n.tr("preferences.hotkeys.clear_all")) {
                        viewModel.resetAllHotkeys()
                    }
                    .controlSize(.small)
                    .fixedSize()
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
        sectionCard(title: L10n.tr("preferences.hotkeys.takeover.title")) {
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
                Text(action.displayName)
                    .font(.system(size: 12.5))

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

// MARK: - Tab 4: Advanced

private struct AdvancedPreferencesTab: View {
    @ObservedObject var viewModel: PreferencesViewModel
    @ObservedObject private var localization = LocalizationManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            sectionCard(title: L10n.tr("preferences.advanced.section.scrolling")) {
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

                Toggle(
                    L10n.tr("preferences.advanced.manual_scrolling"),
                    isOn: Binding(
                        get: { viewModel.preferences.manualScrollingMode },
                        set: { v in viewModel.mutate { $0.manualScrollingMode = v } }
                    )
                )

                Toggle(
                    L10n.tr("preferences.advanced.reverse_scrolling_direction"),
                    isOn: Binding(
                        get: { viewModel.preferences.reverseScrollingCaptureDirection },
                        set: { v in viewModel.mutate { $0.reverseScrollingCaptureDirection = v } }
                    )
                )
            }

            sectionCard(title: L10n.tr("preferences.advanced.section.window_bg")) {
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
                    }
                }

                if viewModel.selectedWindowBackgroundKind == .solidColor {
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

            sectionCard(title: L10n.tr("preferences.advanced.section.url_api")) {
                Toggle(
                    L10n.tr("preferences.advanced.enable_deeplinks"),
                    isOn: Binding(
                        get: { viewModel.preferences.enableDeeplinks },
                        set: { v in viewModel.mutate { $0.enableDeeplinks = v } }
                    )
                )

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
                    }
                }
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall, style: .continuous)
                        .fill(Color.primary.opacity(0.05))
                )
            }

            sectionCard(title: L10n.tr("preferences.advanced.section.history_reset")) {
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

                Toggle(
                    L10n.tr("preferences.advanced.dont_show_splash"),
                    isOn: Binding(
                        get: { viewModel.preferences.dontShowSplash },
                        set: { v in viewModel.mutate { $0.dontShowSplash = v } }
                    )
                )

                Divider().opacity(0.5)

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

private func sectionCard<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: 10) {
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
                .fill(Color.primary.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: BSTheme.cornerRadiusMedium, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1)
        )
    }
}
