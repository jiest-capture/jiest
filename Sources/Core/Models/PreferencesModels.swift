import Carbon.HIToolbox
import Foundation
import UniformTypeIdentifiers

/// Supported save formats including Jiest's smart `Auto (PNG/JPEG)` default (SPEC §11.2 & §13 Tab 2).
public enum ImageExportFormat: String, Sendable, Codable, CaseIterable, Hashable {
    case autoPngJpeg
    case png
    case jpeg
    case webp
    case heic
    case pdf

    public var displayName: String {
        switch self {
        case .autoPngJpeg: return L10n.tr("format.image.auto_png_jpeg")
        case .png: return L10n.tr("format.image.png")
        case .jpeg: return L10n.tr("format.image.jpeg")
        case .webp: return L10n.tr("format.image.webp")
        case .heic: return L10n.tr("format.image.heic")
        case .pdf: return L10n.tr("format.image.pdf")
        }
    }

    public var fileExtension: String {
        switch self {
        case .autoPngJpeg, .png: return "png"
        case .jpeg: return "jpg"
        case .webp: return "webp"
        case .heic: return "heic"
        case .pdf: return "pdf"
        }
    }

    public var mimeType: String {
        switch self {
        case .autoPngJpeg, .png: return "image/png"
        case .jpeg: return "image/jpeg"
        case .webp: return "image/webp"
        case .heic: return "image/heic"
        case .pdf: return "application/pdf"
        }
    }

    public var utType: UTType {
        switch self {
        case .autoPngJpeg, .png: return .png
        case .jpeg: return .jpeg
        case .webp: return .webP
        case .heic: return .heic
        case .pdf: return .pdf
        }
    }

    public var supportsLossyQuality: Bool {
        switch self {
        case .jpeg, .webp, .heic, .autoPngJpeg: return true
        case .png, .pdf: return false
        }
    }

    public var supportsTransparency: Bool {
        self != .jpeg
    }

    public static func fromFileExtension(_ ext: String) -> ImageExportFormat? {
        switch ext.lowercased() {
        case "png": return .png
        case "jpg", "jpeg": return .jpeg
        case "webp": return .webp
        case "heic", "heif": return .heic
        case "pdf": return .pdf
        default: return nil
        }
    }
}

/// Confirmation HUD notification style (SPEC §13 Tab 4).
public enum ConfirmationNotificationStyle: String, Sendable, Codable, CaseIterable, Hashable {
    case customNotification
    case systemNotification
    case none

    public var displayName: String {
        switch self {
        case .customNotification: return L10n.tr("notification_style.custom")
        case .systemNotification: return L10n.tr("notification_style.system")
        case .none: return L10n.tr("notification_style.none")
        }
    }
}

/// Library popover gallery layout modes (`ddlLayout`, SPEC §10.2).
public enum LibraryLayoutMode: String, Sendable, Codable, CaseIterable, Hashable {
    case fileList
    case smallTiles
    case mediumTiles
    case largeTiles

    public var displayName: String {
        switch self {
        case .fileList: return L10n.tr("library_layout.file_list")
        case .smallTiles: return L10n.tr("library_layout.small_tiles")
        case .mediumTiles: return L10n.tr("library_layout.medium_tiles")
        case .largeTiles: return L10n.tr("library_layout.large_tiles")
        }
    }
}

/// Editor window management behavior when opening new captures.
public enum EditorWindowOpenMode: String, Sendable, Codable, CaseIterable, Hashable {
    case singleReuse
    case tabbed
    case multiWindow

    public var displayName: String {
        switch self {
        case .singleReuse: return L10n.tr("preferences.editor.window_mode.single_reuse")
        case .tabbed: return L10n.tr("preferences.editor.window_mode.tabbed")
        case .multiWindow: return L10n.tr("preferences.editor.window_mode.multi_window")
        }
    }
}

/// Preferences window tabs (SPEC §13).
public enum PreferencesTab: String, Sendable, Codable, CaseIterable, Hashable {
    case general
    case capture
    case recording
    case editor
    case saveAndExport
    case hotkeys
    case privacy
    case advanced

    public var displayName: String {
        switch self {
        case .general: return L10n.tr("preferences.tab.general")
        case .capture: return L10n.tr("preferences.tab.capture")
        case .recording: return L10n.tr("preferences.tab.recording")
        case .editor: return L10n.tr("preferences.tab.editor")
        case .saveAndExport: return L10n.tr("preferences.tab.save_export")
        case .hotkeys: return L10n.tr("preferences.tab.hotkeys")
        case .privacy: return L10n.tr("preferences.tab.privacy")
        case .advanced: return L10n.tr("preferences.tab.advanced")
        }
    }

    public var systemImageName: String {
        switch self {
        case .general: return "gearshape"
        case .capture: return "viewfinder"
        case .recording: return "record.circle"
        case .editor: return "pencil.and.outline"
        case .saveAndExport: return "square.and.arrow.down"
        case .hotkeys: return "keyboard"
        case .privacy: return "eye.slash"
        case .advanced: return "slider.horizontal.3"
        }
    }
}

/// Non-secret S3-compatible upload settings (Secret Access Key is stored exclusively in macOS Keychain, SPEC §11.5).
public struct S3UploadConfig: Sendable, Codable, Equatable {
    public var isEnabled: Bool
    public var endpointURL: String
    public var region: String
    public var bucket: String
    public var accessKeyID: String
    public var keyPrefix: String
    public var customPublicBaseURL: String

    public init(
        isEnabled: Bool = false,
        endpointURL: String = "",
        region: String = "us-east-1",
        bucket: String = "",
        accessKeyID: String = "",
        keyPrefix: String = "",
        customPublicBaseURL: String = ""
    ) {
        self.isEnabled = isEnabled
        self.endpointURL = endpointURL
        self.region = region
        self.bucket = bucket
        self.accessKeyID = accessKeyID
        self.keyPrefix = keyPrefix
        self.customPublicBaseURL = customPublicBaseURL
    }

    public var isConfigured: Bool {
        isEnabled && !endpointURL.isEmpty && !bucket.isEmpty && !accessKeyID.isEmpty
    }
}

/// Policy controlling when Retina (2x/3x) screenshots are downscaled to 1x logical pixels.
public enum DownscaleRetinaPolicy: String, Sendable, Codable, CaseIterable, Hashable {
    case global
    case clipboardOnly
    case uploadOnly
    case never

    public var displayName: String {
        switch self {
        case .global: return L10n.tr("preferences.save.downscale_policy.global")
        case .clipboardOnly: return L10n.tr("preferences.save.downscale_policy.clipboard_only")
        case .uploadOnly: return L10n.tr("preferences.save.downscale_policy.upload_only")
        case .never: return L10n.tr("preferences.save.downscale_policy.never")
        }
    }

    public var appliesToSave: Bool {
        self == .global
    }

    public var appliesToClipboard: Bool {
        self == .global || self == .clipboardOnly
    }

    public var appliesToUpload: Bool {
        self == .global || self == .uploadOnly
    }
}

/// User-defined regex rule for custom privacy redaction.
public struct CustomRedactionRule: Sendable, Codable, Identifiable, Equatable, Hashable {
    public static let maxNameLength = 40
    public static let maxPatternLength = 512

    public let id: UUID
    public var name: String
    public var pattern: String
    public var isEnabled: Bool
    public var isCaseInsensitive: Bool

    public var effectivePattern: String {
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        return isCaseInsensitive && !trimmed.isEmpty ? "(?i)" + trimmed : trimmed
    }

    public var patternValidationError: String? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPattern = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            return L10n.tr("preferences.privacy.rules.error.empty_name")
        }
        guard !trimmedPattern.isEmpty else {
            return L10n.tr("preferences.privacy.rules.error.empty_pattern")
        }
        guard trimmedPattern.count <= Self.maxPatternLength else {
            return L10n.tr("preferences.privacy.rules.error.too_long", Self.maxPatternLength)
        }
        guard trimmedName.count <= Self.maxNameLength else {
            return L10n.tr("preferences.privacy.rules.error.too_long", Self.maxNameLength)
        }
        do {
            let regex = try NSRegularExpression(pattern: effectivePattern)
            if regex.firstMatch(in: "", range: NSRange(location: 0, length: 0)) != nil {
                return L10n.tr("preferences.privacy.rules.error.empty_match")
            }
            return nil
        } catch {
            return L10n.tr("preferences.privacy.rules.error.invalid_pattern", error.localizedDescription)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case pattern
        case isEnabled
        case isCaseInsensitive
    }

    public init(
        id: UUID = UUID(),
        name: String,
        pattern: String,
        isEnabled: Bool = true,
        isCaseInsensitive: Bool = true
    ) {
        self.id = id
        self.name = name
        self.pattern = pattern
        self.isEnabled = isEnabled
        self.isCaseInsensitive = isCaseInsensitive
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID(),
            name: try container.decodeIfPresent(String.self, forKey: .name) ?? "",
            pattern: try container.decodeIfPresent(String.self, forKey: .pattern) ?? "",
            isEnabled: try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true,
            isCaseInsensitive: try container.decodeIfPresent(Bool.self, forKey: .isCaseInsensitive) ?? true
        )
    }
}

/// Global hotkey actions supported by Jiest (SPEC §12.1 + Pro Workflows).
public enum HotkeyAction: String, Sendable, Codable, CaseIterable, Hashable {
    case captureFullscreen
    case captureArea
    case captureActiveWindow
    case captureScrollingDown
    case captureScrollingUp
    case repeatLastArea
    case captureDelayed
    case instantOCR
    case loadFromClipboard
    case showApp
    case toggleCaptureStack
    case toggleRecording
    case disableAllClickThrough
    case openLibrary
    case togglePinnedVisibility
    case pinClipboard
    case toggleRecordingPause
    case stopRecording

    public var displayName: String {
        switch self {
        case .captureFullscreen: return L10n.tr("hotkey_action.capture_fullscreen")
        case .captureArea: return L10n.tr("hotkey_action.capture_area")
        case .captureActiveWindow: return L10n.tr("hotkey_action.capture_active_window")
        case .captureScrollingDown: return L10n.tr("hotkey_action.capture_scrolling_down")
        case .captureScrollingUp: return L10n.tr("hotkey_action.capture_scrolling_up")
        case .repeatLastArea: return L10n.tr("hotkey_action.repeat_last_area")
        case .captureDelayed: return L10n.tr("hotkey_action.capture_delayed")
        case .instantOCR: return L10n.tr("hotkey_action.instant_ocr")
        case .loadFromClipboard: return L10n.tr("hotkey_action.load_from_clipboard")
        case .showApp: return L10n.tr("hotkey_action.show_app")
        case .toggleCaptureStack: return L10n.tr("hotkey_action.toggle_capture_stack")
        case .toggleRecording: return L10n.tr("hotkey_action.toggle_recording")
        case .disableAllClickThrough: return L10n.tr("hotkey_action.disable_all_click_through")
        case .openLibrary: return L10n.tr("hotkey_action.open_library")
        case .togglePinnedVisibility: return L10n.tr("hotkey_action.toggle_pinned_visibility")
        case .pinClipboard: return L10n.tr("hotkey_action.pin_clipboard")
        case .toggleRecordingPause: return L10n.tr("hotkey_action.toggle_recording_pause")
        case .stopRecording: return L10n.tr("hotkey_action.stop_recording")
        }
    }
}

/// Modifier flags bitset for global hotkeys.
public struct KeyModifiers: OptionSet, Sendable, Codable, Hashable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let command = KeyModifiers(rawValue: 1 << 0)
    public static let shift = KeyModifiers(rawValue: 1 << 1)
    public static let option = KeyModifiers(rawValue: 1 << 2)
    public static let control = KeyModifiers(rawValue: 1 << 3)

    /// Converts to Carbon `RegisterEventHotKey` modifier mask.
    public var carbonModifiers: UInt32 {
        var mask: UInt32 = 0
        if contains(.command) { mask |= UInt32(cmdKey) }
        if contains(.shift) { mask |= UInt32(shiftKey) }
        if contains(.option) { mask |= UInt32(optionKey) }
        if contains(.control) { mask |= UInt32(controlKey) }
        return mask
    }

    public var symbolString: String {
        var result = ""
        if contains(.control) { result += "⌃" }
        if contains(.option) { result += "⌥" }
        if contains(.shift) { result += "⇧" }
        if contains(.command) { result += "⌘" }
        return result
    }
}

/// Keyboard shortcut combination using macOS Carbon virtual key codes.
public struct KeyCombo: Sendable, Codable, Hashable {
    public var keyCode: UInt32
    public var modifiers: KeyModifiers

    public init(keyCode: UInt32, modifiers: KeyModifiers) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    public var displayString: String {
        "\(modifiers.symbolString)\(Self.keyLabel(for: keyCode))"
    }

    public static func keyLabel(for keyCode: UInt32) -> String {
        switch Int(keyCode) {
        case kVK_ANSI_0: return "0"
        case kVK_ANSI_1: return "1"
        case kVK_ANSI_2: return "2"
        case kVK_ANSI_3: return "3"
        case kVK_ANSI_4: return "4"
        case kVK_ANSI_5: return "5"
        case kVK_ANSI_6: return "6"
        case kVK_ANSI_7: return "7"
        case kVK_ANSI_8: return "8"
        case kVK_ANSI_9: return "9"
        case kVK_ANSI_A: return "A"
        case kVK_ANSI_B: return "B"
        case kVK_ANSI_C: return "C"
        case kVK_ANSI_D: return "D"
        case kVK_ANSI_E: return "E"
        case kVK_ANSI_F: return "F"
        case kVK_ANSI_G: return "G"
        case kVK_ANSI_H: return "H"
        case kVK_ANSI_I: return "I"
        case kVK_ANSI_J: return "J"
        case kVK_ANSI_K: return "K"
        case kVK_ANSI_L: return "L"
        case kVK_ANSI_M: return "M"
        case kVK_ANSI_N: return "N"
        case kVK_ANSI_O: return "O"
        case kVK_ANSI_P: return "P"
        case kVK_ANSI_Q: return "Q"
        case kVK_ANSI_R: return "R"
        case kVK_ANSI_S: return "S"
        case kVK_ANSI_T: return "T"
        case kVK_ANSI_U: return "U"
        case kVK_ANSI_V: return "V"
        case kVK_ANSI_W: return "W"
        case kVK_ANSI_X: return "X"
        case kVK_ANSI_Y: return "Y"
        case kVK_ANSI_Z: return "Z"
        case kVK_ANSI_Minus: return "-"
        case kVK_ANSI_Equal: return "="
        case kVK_ANSI_LeftBracket: return "["
        case kVK_ANSI_RightBracket: return "]"
        case kVK_ANSI_Backslash: return "\\"
        case kVK_ANSI_Semicolon: return ";"
        case kVK_ANSI_Quote: return "'"
        case kVK_ANSI_Comma: return ","
        case kVK_ANSI_Period: return "."
        case kVK_ANSI_Slash: return "/"
        case kVK_ANSI_Grave: return "`"
        case kVK_Space: return L10n.tr("common.space_key")
        case kVK_Return: return "↩"
        case kVK_Escape: return "⎋"
        case kVK_Tab: return "⇥"
        case kVK_Delete: return "⌫"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_UpArrow: return "↑"
        case kVK_DownArrow: return "↓"
        case kVK_F1: return "F1"
        case kVK_F2: return "F2"
        case kVK_F3: return "F3"
        case kVK_F4: return "F4"
        case kVK_F5: return "F5"
        case kVK_F6: return "F6"
        case kVK_F7: return "F7"
        case kVK_F8: return "F8"
        case kVK_F9: return "F9"
        case kVK_F10: return "F10"
        case kVK_F11: return "F11"
        case kVK_F12: return "F12"
        case kVK_F13: return "F13"
        case kVK_F14: return "F14"
        case kVK_F15: return "F15"
        case kVK_F16: return "F16"
        case kVK_F17: return "F17"
        case kVK_F18: return "F18"
        case kVK_F19: return "F19"
        case kVK_F20: return "F20"
        default: return "Key(\(keyCode))"
        }
    }
}

/// Complete `jiest://` URL Scheme API commands (SPEC §12.2).
public enum URLCommand: Sendable, Equatable {
    case show
    case grabFullscreen(then: PostCaptureActions?)
    case grabArea(then: PostCaptureActions?)
    case grabRepeat(then: PostCaptureActions?)
    case grabActiveWindow(then: PostCaptureActions?)
    case grabAnyWindow(then: PostCaptureActions?)
    case grabScrollingDown(then: PostCaptureActions?)
    case grabScrollingUp(then: PostCaptureActions?)
    case grabDelayed(seconds: Int?, then: PostCaptureActions?)
    case grabAppend(then: PostCaptureActions?)
    case ocr
    case loadClipboard
    case loadFile(path: String?)
    case uploads
    case settings(tab: PreferencesTab?)
    case setManualScrolling(enabled: Bool)
    case librarySearch(query: String?)
    case libraryOpen(path: String)
    case libraryReindex(incremental: Bool)
}

/// Persisted user preferences covering all Preferences tabs with Jiest defaults (SPEC §13).
public struct AppPreferences: Sendable, Codable, Equatable {
    // MARK: - Tab 1: General
    public var appLanguage: AppLanguage
    public var launchAtLogin: Bool
    public var afterCaptureActions: PostCaptureActions
    public var areaPostAction: AreaPostAction
    public var thumbnailClosingMode: ThumbnailClosingMode
    public var areaCaptureMode: AreaCaptureMode
    public var windowBackgroundStyle: WindowBackgroundStyle
    public var windowSolidBackgroundHex: String
    public var scrollingMaxHeight: Int
    public var scrollingSpeedLevel: Int
    public var manualScrollingMode: Bool
    public var defaultDelaySeconds: Int
    public var includeCursor: Bool

    // MARK: - Tab 2: Save & Export
    public var saveFolderPath: String
    public var saveFormat: ImageExportFormat
    public var lossyQuality: Double
    public var downscaleRetinaPolicy: DownscaleRetinaPolicy
    public var downscaleRetinaTo1x: Bool {
        get { downscaleRetinaPolicy == .global }
        set { downscaleRetinaPolicy = newValue ? .global : .never }
    }
    public var filenameTemplate: String
    public var s3UploadConfig: S3UploadConfig

    // MARK: - Tab 3: Hotkeys
    public var hotkeys: [HotkeyAction: KeyCombo]

    // MARK: - Tab 4: Advanced
    public var primaryOCRLanguage: String
    public var ocrRemoveLineBreaks: Bool
    public var hideMenuBarIcon: Bool
    public var dontShowSplash: Bool
    public var mainWindowAlwaysOnTop: Bool
    public var reverseMouseWheelZoom: Bool
    public var reverseScrollingCaptureDirection: Bool
    public var largerDefaultWindow: Bool
    public var escHideCopyImage: Bool
    public var escHideSaveImage: Bool
    public var confirmationStyle: ConfirmationNotificationStyle
    public var enableDeeplinks: Bool
    public var defaultColorFormat: ColorCopyFormat
    public var defaultContrastStandard: ContrastStandard

    // MARK: - Persisted Editor & UI State
    public var snapToObjects: Bool
    public var measurementUnit: MeasurementUnit
    public var libraryLayoutMode: LibraryLayoutMode
    public var defaultAnnotationStyle: AnnotationStyle
    public var defaultBackdrop: BackdropConfig
    public var sessionHistoryLimit: Int

    // MARK: - M1 & Pro Workflow Enhancements
    public var autoRedactionConfig: AutoRedactionConfig
    public var persistPinnedWindows: Bool
    public var enableBackgroundOCRIndexing: Bool
    public var saveEditableSidecar: Bool
    public var cloudUploadConfig: CloudUploadConfig
    public var enableSmartElementDetection: Bool
    public var recordingConfig: RecordingConfig
    public var areaCaptureConfirmBeforeFinish: Bool

    // MARK: - AI Indexing & Privacy Governance
    public var ocrIndexPrivacyPolicy: OCRIndexPrivacyPolicy
    public var excludedIndexBundleIDs: [String]
    public var enableCoreSpotlightIndexing: Bool
    public var enableSemanticVisualIndexing: Bool
    public var customRedactionRules: [CustomRedactionRule]
    public var customSensitiveKeywords: [String]
    public var libraryAutoCleanupDays: Int
    public var libraryMaxDiskMB: Int

    // MARK: - Quick Preview, Editor Workflow & Presets
    public var quickPreviewAutoDismissSeconds: Double
    public var quickPreviewMaxStackCount: Int
    public var editorWindowMode: EditorWindowOpenMode
    public var autoCloseEditorAfterCopy: Bool
    public var returnToSelectAfterDrawing: Bool
    public var compactMenuBarMode: Bool
    public var backdropPresets: [BackdropPreset]
    public var annotationStylePresets: [AnnotationStylePreset]

    // MARK: - Internal Migration Markers
    private let autoCopyDefaultApplied: Bool
    private let jiestFilenameTemplateDefaultApplied: Bool

    private enum CodingKeys: String, CodingKey {
        case appLanguage
        case launchAtLogin
        case afterCaptureActions
        case areaPostAction
        case thumbnailClosingMode
        case areaCaptureMode
        case windowBackgroundStyle
        case windowSolidBackgroundHex
        case scrollingMaxHeight
        case scrollingSpeedLevel
        case manualScrollingMode
        case defaultDelaySeconds
        case includeCursor
        case saveFolderPath
        case saveFormat
        case lossyQuality
        case downscaleRetinaPolicy
        case filenameTemplate
        case s3UploadConfig
        case hotkeys
        case primaryOCRLanguage
        case ocrRemoveLineBreaks
        case hideMenuBarIcon
        case dontShowSplash
        case mainWindowAlwaysOnTop
        case reverseMouseWheelZoom
        case reverseScrollingCaptureDirection
        case largerDefaultWindow
        case escHideCopyImage
        case escHideSaveImage
        case confirmationStyle
        case enableDeeplinks
        case defaultColorFormat
        case defaultContrastStandard
        case snapToObjects
        case measurementUnit
        case libraryLayoutMode
        case defaultAnnotationStyle
        case defaultBackdrop
        case sessionHistoryLimit
        case autoRedactionConfig
        case persistPinnedWindows
        case enableBackgroundOCRIndexing
        case saveEditableSidecar
        case cloudUploadConfig
        case enableSmartElementDetection
        case recordingConfig
        case areaCaptureConfirmBeforeFinish
        case ocrIndexPrivacyPolicy
        case excludedIndexBundleIDs
        case enableCoreSpotlightIndexing
        case enableSemanticVisualIndexing
        case customRedactionRules
        case customSensitiveKeywords
        case libraryAutoCleanupDays
        case libraryMaxDiskMB
        case quickPreviewAutoDismissSeconds
        case quickPreviewMaxStackCount
        case editorWindowMode
        case autoCloseEditorAfterCopy
        case returnToSelectAfterDrawing
        case compactMenuBarMode
        case backdropPresets
        case annotationStylePresets
        case autoCopyDefaultApplied
        case jiestFilenameTemplateDefaultApplied
    }

    private enum LegacyCodingKeys: String, CodingKey {
        case downscaleRetinaTo1x
    }

    public init(
        appLanguage: AppLanguage = .system,
        launchAtLogin: Bool = false,
        afterCaptureActions: PostCaptureActions = [.show, .copy],
        areaPostAction: AreaPostAction = .editor,
        thumbnailClosingMode: ThumbnailClosingMode = .automatically,
        areaCaptureMode: AreaCaptureMode = .advanced,
        windowBackgroundStyle: WindowBackgroundStyle = .transparent,
        windowSolidBackgroundHex: String = WindowBackgroundStyle.defaultSolidHex,
        scrollingMaxHeight: Int = 20_000,
        scrollingSpeedLevel: Int = 2,
        manualScrollingMode: Bool = false,
        defaultDelaySeconds: Int = 3,
        includeCursor: Bool = false,
        saveFolderPath: String = Self.defaultSaveFolderPath,
        saveFormat: ImageExportFormat = .autoPngJpeg,
        lossyQuality: Double = 0.85,
        downscaleRetinaTo1x: Bool = false,
        downscaleRetinaPolicy: DownscaleRetinaPolicy? = nil,
        filenameTemplate: String = FilenameTemplateEngine.defaultTemplate,
        s3UploadConfig: S3UploadConfig = S3UploadConfig(),
        hotkeys: [HotkeyAction: KeyCombo] = [:],
        primaryOCRLanguage: String = "auto",
        ocrRemoveLineBreaks: Bool = false,
        hideMenuBarIcon: Bool = false,
        dontShowSplash: Bool = false,
        mainWindowAlwaysOnTop: Bool = false,
        reverseMouseWheelZoom: Bool = false,
        reverseScrollingCaptureDirection: Bool = false,
        largerDefaultWindow: Bool = false,
        escHideCopyImage: Bool = false,
        escHideSaveImage: Bool = false,
        confirmationStyle: ConfirmationNotificationStyle = .customNotification,
        enableDeeplinks: Bool = false,
        defaultColorFormat: ColorCopyFormat = .hex,
        defaultContrastStandard: ContrastStandard = .wcag21,
        snapToObjects: Bool = true,
        measurementUnit: MeasurementUnit = .pixels,
        libraryLayoutMode: LibraryLayoutMode = .mediumTiles,
        defaultAnnotationStyle: AnnotationStyle = AnnotationStyle(),
        defaultBackdrop: BackdropConfig = BackdropConfig(),
        sessionHistoryLimit: Int = 20,
        autoRedactionConfig: AutoRedactionConfig = AutoRedactionConfig(),
        persistPinnedWindows: Bool = true,
        enableBackgroundOCRIndexing: Bool = true,
        saveEditableSidecar: Bool = true,
        cloudUploadConfig: CloudUploadConfig? = nil,
        enableSmartElementDetection: Bool = true,
        recordingConfig: RecordingConfig = RecordingConfig(),
        areaCaptureConfirmBeforeFinish: Bool = false,
        ocrIndexPrivacyPolicy: OCRIndexPrivacyPolicy = .redactHighRisk,
        excludedIndexBundleIDs: [String] = [],
        enableCoreSpotlightIndexing: Bool = true,
        enableSemanticVisualIndexing: Bool = true,
        customRedactionRules: [CustomRedactionRule] = [],
        customSensitiveKeywords: [String] = [],
        libraryAutoCleanupDays: Int = 0,
        libraryMaxDiskMB: Int = 0,
        quickPreviewAutoDismissSeconds: Double = 12.0,
        quickPreviewMaxStackCount: Int = 4,
        editorWindowMode: EditorWindowOpenMode = .tabbed,
        autoCloseEditorAfterCopy: Bool = false,
        returnToSelectAfterDrawing: Bool = false,
        compactMenuBarMode: Bool = true,
        backdropPresets: [BackdropPreset] = BackdropPreset.builtInDefaults,
        annotationStylePresets: [AnnotationStylePreset] = []
    ) {
        self.appLanguage = appLanguage
        self.launchAtLogin = launchAtLogin
        self.afterCaptureActions = afterCaptureActions
        self.areaPostAction = areaPostAction
        self.thumbnailClosingMode = thumbnailClosingMode
        self.areaCaptureMode = areaCaptureMode
        self.windowBackgroundStyle = windowBackgroundStyle
        self.windowSolidBackgroundHex = windowSolidBackgroundHex
        self.scrollingMaxHeight = max(500, scrollingMaxHeight)
        self.scrollingSpeedLevel = max(0, min(3, scrollingSpeedLevel))
        self.manualScrollingMode = manualScrollingMode
        self.defaultDelaySeconds = max(1, min(60, defaultDelaySeconds))
        self.includeCursor = includeCursor
        self.saveFolderPath = saveFolderPath
        self.saveFormat = saveFormat
        self.lossyQuality = min(max(lossyQuality, 0.5), 1.0)
        self.downscaleRetinaPolicy = downscaleRetinaPolicy ?? (downscaleRetinaTo1x ? .global : .never)
        self.filenameTemplate = filenameTemplate
        self.s3UploadConfig = s3UploadConfig
        self.hotkeys = hotkeys
        self.primaryOCRLanguage = primaryOCRLanguage
        self.ocrRemoveLineBreaks = ocrRemoveLineBreaks
        self.hideMenuBarIcon = hideMenuBarIcon
        self.dontShowSplash = dontShowSplash
        self.mainWindowAlwaysOnTop = mainWindowAlwaysOnTop
        self.reverseMouseWheelZoom = reverseMouseWheelZoom
        self.reverseScrollingCaptureDirection = reverseScrollingCaptureDirection
        self.largerDefaultWindow = largerDefaultWindow
        self.escHideCopyImage = escHideCopyImage
        self.escHideSaveImage = escHideSaveImage
        self.confirmationStyle = confirmationStyle
        self.enableDeeplinks = enableDeeplinks
        self.defaultColorFormat = defaultColorFormat
        self.defaultContrastStandard = defaultContrastStandard
        self.snapToObjects = snapToObjects
        self.measurementUnit = measurementUnit
        self.libraryLayoutMode = libraryLayoutMode
        self.defaultAnnotationStyle = defaultAnnotationStyle
        self.defaultBackdrop = defaultBackdrop
        self.sessionHistoryLimit = max(1, sessionHistoryLimit)
        self.autoRedactionConfig = autoRedactionConfig
        self.persistPinnedWindows = persistPinnedWindows
        self.enableBackgroundOCRIndexing = enableBackgroundOCRIndexing
        self.saveEditableSidecar = saveEditableSidecar
        self.cloudUploadConfig = cloudUploadConfig ?? CloudUploadConfig(s3Config: s3UploadConfig)
        self.enableSmartElementDetection = enableSmartElementDetection
        self.recordingConfig = recordingConfig
        self.areaCaptureConfirmBeforeFinish = areaCaptureConfirmBeforeFinish
        self.ocrIndexPrivacyPolicy = ocrIndexPrivacyPolicy
        self.excludedIndexBundleIDs = excludedIndexBundleIDs
        self.enableCoreSpotlightIndexing = enableCoreSpotlightIndexing
        self.enableSemanticVisualIndexing = enableSemanticVisualIndexing
        self.customRedactionRules = customRedactionRules
        self.customSensitiveKeywords = customSensitiveKeywords
        self.libraryAutoCleanupDays = max(0, libraryAutoCleanupDays)
        self.libraryMaxDiskMB = max(0, libraryMaxDiskMB)
        self.quickPreviewAutoDismissSeconds = max(0.0, quickPreviewAutoDismissSeconds)
        self.quickPreviewMaxStackCount = max(1, quickPreviewMaxStackCount)
        self.editorWindowMode = editorWindowMode
        self.autoCloseEditorAfterCopy = autoCloseEditorAfterCopy
        self.returnToSelectAfterDrawing = returnToSelectAfterDrawing
        self.compactMenuBarMode = compactMenuBarMode
        self.backdropPresets = backdropPresets
        self.annotationStylePresets = annotationStylePresets
        self.autoCopyDefaultApplied = true
        self.jiestFilenameTemplateDefaultApplied = true
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = AppPreferences()
        let hasAutoCopyDefaultApplied = try container.decodeIfPresent(Bool.self, forKey: .autoCopyDefaultApplied) ?? false
        var decodedAfterCaptureActions = try container.decodeIfPresent(PostCaptureActions.self, forKey: .afterCaptureActions) ?? defaults.afterCaptureActions
        if !hasAutoCopyDefaultApplied {
            decodedAfterCaptureActions.insert(.copy)
        }
        let hasJiestFilenameTemplateDefaultApplied = try container.decodeIfPresent(Bool.self, forKey: .jiestFilenameTemplateDefaultApplied) ?? false
        var decodedFilenameTemplate = try container.decodeIfPresent(String.self, forKey: .filenameTemplate) ?? defaults.filenameTemplate
        if !hasJiestFilenameTemplateDefaultApplied, decodedFilenameTemplate == FilenameTemplateEngine.legacyDefaultTemplate {
            decodedFilenameTemplate = FilenameTemplateEngine.defaultTemplate
        }
        let decodedS3Config = try container.decodeIfPresent(S3UploadConfig.self, forKey: .s3UploadConfig) ?? defaults.s3UploadConfig
        let decodedCloudConfig = try container.decodeIfPresent(CloudUploadConfig.self, forKey: .cloudUploadConfig)
            ?? CloudUploadConfig(s3Config: decodedS3Config)
        let legacyContainer = try decoder.container(keyedBy: LegacyCodingKeys.self)
        let decodedDownscalePolicy: DownscaleRetinaPolicy
        if let policy = try container.decodeIfPresent(DownscaleRetinaPolicy.self, forKey: .downscaleRetinaPolicy) {
            decodedDownscalePolicy = policy
        } else if let legacyDownscale = try legacyContainer.decodeIfPresent(Bool.self, forKey: .downscaleRetinaTo1x) {
            decodedDownscalePolicy = legacyDownscale ? .global : .never
        } else {
            decodedDownscalePolicy = defaults.downscaleRetinaPolicy
        }
        self.init(
            appLanguage: try container.decodeIfPresent(AppLanguage.self, forKey: .appLanguage) ?? defaults.appLanguage,
            launchAtLogin: try container.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? defaults.launchAtLogin,
            afterCaptureActions: decodedAfterCaptureActions,
            areaPostAction: try container.decodeIfPresent(AreaPostAction.self, forKey: .areaPostAction) ?? defaults.areaPostAction,
            thumbnailClosingMode: try container.decodeIfPresent(ThumbnailClosingMode.self, forKey: .thumbnailClosingMode) ?? defaults.thumbnailClosingMode,
            areaCaptureMode: try container.decodeIfPresent(AreaCaptureMode.self, forKey: .areaCaptureMode) ?? defaults.areaCaptureMode,
            windowBackgroundStyle: try container.decodeIfPresent(WindowBackgroundStyle.self, forKey: .windowBackgroundStyle) ?? defaults.windowBackgroundStyle,
            windowSolidBackgroundHex: try container.decodeIfPresent(String.self, forKey: .windowSolidBackgroundHex) ?? defaults.windowSolidBackgroundHex,
            scrollingMaxHeight: try container.decodeIfPresent(Int.self, forKey: .scrollingMaxHeight) ?? defaults.scrollingMaxHeight,
            scrollingSpeedLevel: try container.decodeIfPresent(Int.self, forKey: .scrollingSpeedLevel) ?? defaults.scrollingSpeedLevel,
            manualScrollingMode: try container.decodeIfPresent(Bool.self, forKey: .manualScrollingMode) ?? defaults.manualScrollingMode,
            defaultDelaySeconds: try container.decodeIfPresent(Int.self, forKey: .defaultDelaySeconds) ?? defaults.defaultDelaySeconds,
            includeCursor: try container.decodeIfPresent(Bool.self, forKey: .includeCursor) ?? defaults.includeCursor,
            saveFolderPath: try container.decodeIfPresent(String.self, forKey: .saveFolderPath) ?? defaults.saveFolderPath,
            saveFormat: try container.decodeIfPresent(ImageExportFormat.self, forKey: .saveFormat) ?? defaults.saveFormat,
            lossyQuality: try container.decodeIfPresent(Double.self, forKey: .lossyQuality) ?? defaults.lossyQuality,
            downscaleRetinaPolicy: decodedDownscalePolicy,
            filenameTemplate: decodedFilenameTemplate,
            s3UploadConfig: decodedS3Config,
            hotkeys: Self.decodeHotkeysLosslessly(from: container) ?? defaults.hotkeys,
            primaryOCRLanguage: try container.decodeIfPresent(String.self, forKey: .primaryOCRLanguage) ?? defaults.primaryOCRLanguage,
            ocrRemoveLineBreaks: try container.decodeIfPresent(Bool.self, forKey: .ocrRemoveLineBreaks) ?? defaults.ocrRemoveLineBreaks,
            hideMenuBarIcon: try container.decodeIfPresent(Bool.self, forKey: .hideMenuBarIcon) ?? defaults.hideMenuBarIcon,
            dontShowSplash: try container.decodeIfPresent(Bool.self, forKey: .dontShowSplash) ?? defaults.dontShowSplash,
            mainWindowAlwaysOnTop: try container.decodeIfPresent(Bool.self, forKey: .mainWindowAlwaysOnTop) ?? defaults.mainWindowAlwaysOnTop,
            reverseMouseWheelZoom: try container.decodeIfPresent(Bool.self, forKey: .reverseMouseWheelZoom) ?? defaults.reverseMouseWheelZoom,
            reverseScrollingCaptureDirection: try container.decodeIfPresent(Bool.self, forKey: .reverseScrollingCaptureDirection) ?? defaults.reverseScrollingCaptureDirection,
            largerDefaultWindow: try container.decodeIfPresent(Bool.self, forKey: .largerDefaultWindow) ?? defaults.largerDefaultWindow,
            escHideCopyImage: try container.decodeIfPresent(Bool.self, forKey: .escHideCopyImage) ?? defaults.escHideCopyImage,
            escHideSaveImage: try container.decodeIfPresent(Bool.self, forKey: .escHideSaveImage) ?? defaults.escHideSaveImage,
            confirmationStyle: try container.decodeIfPresent(ConfirmationNotificationStyle.self, forKey: .confirmationStyle) ?? defaults.confirmationStyle,
            enableDeeplinks: try container.decodeIfPresent(Bool.self, forKey: .enableDeeplinks) ?? defaults.enableDeeplinks,
            defaultColorFormat: try container.decodeIfPresent(ColorCopyFormat.self, forKey: .defaultColorFormat) ?? defaults.defaultColorFormat,
            defaultContrastStandard: try container.decodeIfPresent(ContrastStandard.self, forKey: .defaultContrastStandard) ?? defaults.defaultContrastStandard,
            snapToObjects: try container.decodeIfPresent(Bool.self, forKey: .snapToObjects) ?? defaults.snapToObjects,
            measurementUnit: try container.decodeIfPresent(MeasurementUnit.self, forKey: .measurementUnit) ?? defaults.measurementUnit,
            libraryLayoutMode: try container.decodeIfPresent(LibraryLayoutMode.self, forKey: .libraryLayoutMode) ?? defaults.libraryLayoutMode,
            defaultAnnotationStyle: try container.decodeIfPresent(AnnotationStyle.self, forKey: .defaultAnnotationStyle) ?? defaults.defaultAnnotationStyle,
            defaultBackdrop: try container.decodeIfPresent(BackdropConfig.self, forKey: .defaultBackdrop) ?? defaults.defaultBackdrop,
            sessionHistoryLimit: try container.decodeIfPresent(Int.self, forKey: .sessionHistoryLimit) ?? defaults.sessionHistoryLimit,
            autoRedactionConfig: try container.decodeIfPresent(AutoRedactionConfig.self, forKey: .autoRedactionConfig) ?? defaults.autoRedactionConfig,
            persistPinnedWindows: try container.decodeIfPresent(Bool.self, forKey: .persistPinnedWindows) ?? defaults.persistPinnedWindows,
            enableBackgroundOCRIndexing: try container.decodeIfPresent(Bool.self, forKey: .enableBackgroundOCRIndexing) ?? defaults.enableBackgroundOCRIndexing,
            saveEditableSidecar: try container.decodeIfPresent(Bool.self, forKey: .saveEditableSidecar) ?? defaults.saveEditableSidecar,
            cloudUploadConfig: decodedCloudConfig,
            enableSmartElementDetection: try container.decodeIfPresent(Bool.self, forKey: .enableSmartElementDetection) ?? defaults.enableSmartElementDetection,
            recordingConfig: try container.decodeIfPresent(RecordingConfig.self, forKey: .recordingConfig) ?? defaults.recordingConfig,
            areaCaptureConfirmBeforeFinish: try container.decodeIfPresent(Bool.self, forKey: .areaCaptureConfirmBeforeFinish) ?? defaults.areaCaptureConfirmBeforeFinish,
            ocrIndexPrivacyPolicy: try container.decodeIfPresent(OCRIndexPrivacyPolicy.self, forKey: .ocrIndexPrivacyPolicy) ?? defaults.ocrIndexPrivacyPolicy,
            excludedIndexBundleIDs: try container.decodeIfPresent([String].self, forKey: .excludedIndexBundleIDs) ?? defaults.excludedIndexBundleIDs,
            enableCoreSpotlightIndexing: try container.decodeIfPresent(Bool.self, forKey: .enableCoreSpotlightIndexing) ?? defaults.enableCoreSpotlightIndexing,
            enableSemanticVisualIndexing: try container.decodeIfPresent(Bool.self, forKey: .enableSemanticVisualIndexing) ?? defaults.enableSemanticVisualIndexing,
            customRedactionRules: try container.decodeIfPresent([CustomRedactionRule].self, forKey: .customRedactionRules) ?? defaults.customRedactionRules,
            customSensitiveKeywords: try container.decodeIfPresent([String].self, forKey: .customSensitiveKeywords) ?? defaults.customSensitiveKeywords,
            libraryAutoCleanupDays: try container.decodeIfPresent(Int.self, forKey: .libraryAutoCleanupDays) ?? defaults.libraryAutoCleanupDays,
            libraryMaxDiskMB: try container.decodeIfPresent(Int.self, forKey: .libraryMaxDiskMB) ?? defaults.libraryMaxDiskMB,
            quickPreviewAutoDismissSeconds: try container.decodeIfPresent(Double.self, forKey: .quickPreviewAutoDismissSeconds) ?? defaults.quickPreviewAutoDismissSeconds,
            quickPreviewMaxStackCount: try container.decodeIfPresent(Int.self, forKey: .quickPreviewMaxStackCount) ?? defaults.quickPreviewMaxStackCount,
            editorWindowMode: try container.decodeIfPresent(EditorWindowOpenMode.self, forKey: .editorWindowMode) ?? defaults.editorWindowMode,
            autoCloseEditorAfterCopy: try container.decodeIfPresent(Bool.self, forKey: .autoCloseEditorAfterCopy) ?? defaults.autoCloseEditorAfterCopy,
            returnToSelectAfterDrawing: try container.decodeIfPresent(Bool.self, forKey: .returnToSelectAfterDrawing) ?? defaults.returnToSelectAfterDrawing,
            compactMenuBarMode: try container.decodeIfPresent(Bool.self, forKey: .compactMenuBarMode) ?? defaults.compactMenuBarMode,
            backdropPresets: try container.decodeIfPresent([BackdropPreset].self, forKey: .backdropPresets) ?? defaults.backdropPresets,
            annotationStylePresets: try container.decodeIfPresent([AnnotationStylePreset].self, forKey: .annotationStylePresets) ?? defaults.annotationStylePresets
        )
    }

    public var effectiveWindowBackgroundStyle: WindowBackgroundStyle {
        switch windowBackgroundStyle {
        case .solidColor:
            return .solidColor(hex: windowSolidBackgroundHex)
        default:
            return windowBackgroundStyle
        }
    }

    private struct DynamicStringCodingKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }

        init?(stringValue: String) {
            self.stringValue = stringValue
        }

        init?(intValue: Int) {
            nil
        }
    }

    /// Decodes persisted hotkey bindings losslessly across both JSON object (`[String: KeyCombo]`)
    /// and Swift's alternating JSON array (`[key, value, ...]`) dictionary encodings, silently
    /// dropping retired actions (such as `captureAnyWindow`) and migrating a legacy `captureAnyWindow`
    /// shortcut to `.captureArea` when `.captureArea` is unset and the combo is not already bound.
    private static func decodeHotkeysLosslessly(
        from container: KeyedDecodingContainer<CodingKeys>
    ) -> [HotkeyAction: KeyCombo]? {
        guard container.contains(.hotkeys) else {
            return nil
        }

        var result: [HotkeyAction: KeyCombo] = [:]
        var migratedAnyWindowCombo: KeyCombo?

        if let objectContainer = try? container.nestedContainer(keyedBy: DynamicStringCodingKey.self, forKey: .hotkeys) {
            for key in objectContainer.allKeys {
                guard let combo = try? objectContainer.decode(KeyCombo.self, forKey: key) else {
                    continue
                }
                if key.stringValue == "captureAnyWindow" {
                    migratedAnyWindowCombo = combo
                } else if let action = HotkeyAction(rawValue: key.stringValue) {
                    result[action] = combo
                }
            }
        } else if var arrayContainer = try? container.nestedUnkeyedContainer(forKey: .hotkeys) {
            while !arrayContainer.isAtEnd {
                guard let rawKey = try? arrayContainer.decode(String.self) else {
                    break
                }
                guard !arrayContainer.isAtEnd,
                      let combo = try? arrayContainer.decode(KeyCombo.self) else {
                    break
                }
                if rawKey == "captureAnyWindow" {
                    migratedAnyWindowCombo = combo
                } else if let action = HotkeyAction(rawValue: rawKey) {
                    result[action] = combo
                }
            }
        } else {
            return nil
        }

        if result[.captureArea] == nil,
           let migrated = migratedAnyWindowCombo,
           !result.values.contains(migrated) {
            result[.captureArea] = migrated
        }

        return result
    }

    public static var defaultSaveFolderPath: String {
        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        return desktop?.path ?? NSHomeDirectory()
    }
}
