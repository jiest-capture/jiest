import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import SwiftUI

// MARK: - Test Environment Detection

/// Guard preventing blocking modal panels or disruptive window activation during headless XCTest runs.
enum UIRuntimeEnvironment {
    static var isUnitTestHost: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }
}

// MARK: - Design Tokens

enum BSTheme {
    static let cornerRadiusSmall: CGFloat = 6
    static let cornerRadiusMedium: CGFloat = 10
    static let cornerRadiusLarge: CGFloat = 14
    static let toolbarHeight: CGFloat = 44
    static let subToolbarHeight: CGFloat = 38
    static let statusBarHeight: CGFloat = 28
    static let titlebarTrafficLightSafeWidth: CGFloat = 74
    static let backdropInspectorWidth: CGFloat = 278
    static let hairlineOpacity: Double = 0.14
    static let toolbarGroupCornerRadius: CGFloat = 8
    static let toolbarGroupBackgroundOpacity: Double = 0.06
    static let toolbarGroupBorderOpacity: Double = 0.12
    static let hudCornerRadius: CGFloat = 12
    static let hudShadowRadius: CGFloat = 14
    static let layerPanelWidth: CGFloat = 220
    static let minimapMaxWidth: CGFloat = 160
    static let minimapMaxHeight: CGFloat = 110

    static let editorPopoverWidthSmall: CGFloat = 276
    static let editorPopoverWidthMedium: CGFloat = 340
    static let popoverWidthCompact: CGFloat = 380
    static let popoverHeightCompact: CGFloat = 480
    static let popoverWidthExpanded: CGFloat = 580
    static let popoverHeightExpanded: CGFloat = 640

    static let backdropSolidPresets: [BSColor] = [
        BSColor(r8: 245, g8: 246, b8: 250),
        BSColor(r8: 226, g8: 232, b8: 240),
        BSColor(r8: 30, g8: 41, b8: 59),
        BSColor(r8: 15, g8: 23, b8: 42),
        BSColor(r8: 254, g8: 226, b8: 226),
        BSColor(r8: 254, g8: 243, b8: 199),
        BSColor(r8: 209, g8: 250, b8: 229),
        BSColor(r8: 219, g8: 234, b8: 254),
        BSColor(r8: 237, g8: 233, b8: 254),
        BSColor(r8: 252, g8: 231, b8: 243),
        BSColor(r8: 99, g8: 102, b8: 241),
        BSColor(r8: 16, g8: 185, b8: 129)
    ]

    struct GradientPreset: Identifiable, Sendable {
        let id: String
        let nameKey: String
        let from: BSColor
        let to: BSColor
        let type: BackdropGradientType
        let seed: UInt64

        var name: String {
            L10n.tr(nameKey)
        }
    }

    static let backdropGradientPresets: [GradientPreset] = [
        GradientPreset(
            id: "sunset-mesh",
            nameKey: "backdrop.preset.sunset",
            from: BSColor(r8: 99, g8: 102, b8: 241),
            to: BSColor(r8: 236, g8: 72, b8: 153),
            type: .mesh,
            seed: 42
        ),
        GradientPreset(
            id: "ocean-diagonal",
            nameKey: "backdrop.preset.ocean",
            from: BSColor(r8: 14, g8: 165, b8: 233),
            to: BSColor(r8: 99, g8: 102, b8: 241),
            type: .diagonal,
            seed: 108
        ),
        GradientPreset(
            id: "aurora-mesh",
            nameKey: "backdrop.preset.aurora",
            from: BSColor(r8: 16, g8: 185, b8: 129),
            to: BSColor(r8: 59, g8: 130, b8: 246),
            type: .mesh,
            seed: 256
        ),
        GradientPreset(
            id: "peach-diagonal",
            nameKey: "backdrop.preset.peach",
            from: BSColor(r8: 251, g8: 146, b8: 60),
            to: BSColor(r8: 244, g8: 63, b8: 94),
            type: .diagonal,
            seed: 314
        ),
        GradientPreset(
            id: "midnight-radial",
            nameKey: "backdrop.preset.midnight",
            from: BSColor(r8: 51, g8: 65, b8: 85),
            to: BSColor(r8: 15, g8: 23, b8: 42),
            type: .radial,
            seed: 512
        ),
        GradientPreset(
            id: "lavender-vertical",
            nameKey: "backdrop.preset.lavender",
            from: BSColor(r8: 168, g8: 85, b8: 247),
            to: BSColor(r8: 236, g8: 72, b8: 153),
            type: .vertical,
            seed: 777
        ),
        GradientPreset(
            id: "mint-vertical",
            nameKey: "backdrop.preset.mint",
            from: BSColor(r8: 45, g8: 212, b8: 191),
            to: BSColor(r8: 16, g8: 185, b8: 129),
            type: .vertical,
            seed: 888
        ),
        GradientPreset(
            id: "gold-radial",
            nameKey: "backdrop.preset.amber",
            from: BSColor(r8: 251, g8: 191, b8: 36),
            to: BSColor(r8: 234, g8: 88, b8: 12),
            type: .radial,
            seed: 999
        )
    ]

    struct WallpaperPreset: Identifiable, Sendable {
        let id: String
        let nameKey: String
        let colors: [BSColor]

        var name: String {
            L10n.tr(nameKey)
        }
    }

    static let wallpaperPresets: [WallpaperPreset] = [
        WallpaperPreset(
            id: "aurora",
            nameKey: "backdrop.preset.aurora",
            colors: [BSColor(r8: 16, g8: 185, b8: 129), BSColor(r8: 59, g8: 130, b8: 246), BSColor(r8: 139, g8: 92, b8: 246)]
        ),
        WallpaperPreset(
            id: "sunset",
            nameKey: "backdrop.preset.sunset",
            colors: [BSColor(r8: 251, g8: 146, b8: 60), BSColor(r8: 244, g8: 63, b8: 94), BSColor(r8: 147, g8: 51, b8: 234)]
        ),
        WallpaperPreset(
            id: "ocean",
            nameKey: "backdrop.preset.ocean",
            colors: [BSColor(r8: 14, g8: 165, b8: 233), BSColor(r8: 37, g8: 99, b8: 235), BSColor(r8: 30, g8: 58, b8: 138)]
        ),
        WallpaperPreset(
            id: "sonoma",
            nameKey: "backdrop.preset.sonoma",
            colors: [BSColor(r8: 37, g8: 99, b8: 235), BSColor(r8: 147, g8: 51, b8: 234), BSColor(r8: 244, g8: 114, b8: 182)]
        ),
        WallpaperPreset(
            id: "sequoia",
            nameKey: "backdrop.preset.sequoia",
            colors: [BSColor(r8: 6, g8: 78, b8: 59), BSColor(r8: 16, g8: 185, b8: 129), BSColor(r8: 110, g8: 231, b8: 183)]
        ),
        WallpaperPreset(
            id: "lavender",
            nameKey: "backdrop.preset.lavender",
            colors: [BSColor(r8: 168, g8: 85, b8: 247), BSColor(r8: 192, g8: 132, b8: 252), BSColor(r8: 236, g8: 72, b8: 153)]
        ),
        WallpaperPreset(
            id: "amber",
            nameKey: "backdrop.preset.amber",
            colors: [BSColor(r8: 251, g8: 191, b8: 36), BSColor(r8: 245, g8: 158, b8: 11), BSColor(r8: 234, g8: 88, b8: 12)]
        ),
        WallpaperPreset(
            id: "monochrome",
            nameKey: "backdrop.preset.mono",
            colors: [BSColor(r8: 15, g8: 23, b8: 42), BSColor(r8: 51, g8: 65, b8: 85), BSColor(r8: 148, g8: 163, b8: 184)]
        )
    ]
}

// MARK: - KeyCombo Formatting & Validation Helpers

/// Pure formatting, validation, conflict detection, and AppKit bridge helpers for `KeyCombo`.
public enum ShortcutFormatting {
    /// Function key codes allowed without modifier flags.
    private static let standaloneFunctionKeyCodes: Set<Int> = [
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6,
        kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12
    ]

    /// Pure modifier key codes that cannot be registered as shortcuts on their own.
    private static let modifierOnlyKeyCodes: Set<Int> = [
        kVK_Command, kVK_RightCommand,
        kVK_Shift, kVK_RightShift,
        kVK_Option, kVK_RightOption,
        kVK_Control, kVK_RightControl,
        kVK_CapsLock, kVK_Function
    ]

    /// Validates whether a recorded `KeyCombo` is safe and eligible as a global hotkey.
    public static func isValidGlobalShortcut(_ combo: KeyCombo) -> Bool {
        let code = Int(combo.keyCode)
        if modifierOnlyKeyCodes.contains(code) {
            return false
        }
        if code == kVK_Escape || code == kVK_Delete || code == kVK_ForwardDelete {
            return !combo.modifiers.isEmpty
        }
        if standaloneFunctionKeyCodes.contains(code) {
            return true
        }
        return !combo.modifiers.isEmpty
    }

    /// Converts AppKit `NSEvent.ModifierFlags` into Core `KeyModifiers`.
    public static func keyModifiers(from flags: NSEvent.ModifierFlags) -> KeyModifiers {
        let masked = flags.intersection(.deviceIndependentFlagsMask)
        var result: KeyModifiers = []
        if masked.contains(.command) { result.insert(.command) }
        if masked.contains(.shift) { result.insert(.shift) }
        if masked.contains(.option) { result.insert(.option) }
        if masked.contains(.control) { result.insert(.control) }
        return result
    }

    /// Converts Core `KeyModifiers` into AppKit `NSEvent.ModifierFlags`.
    public static func modifierFlags(from modifiers: KeyModifiers) -> NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if modifiers.contains(.command) { flags.insert(.command) }
        if modifiers.contains(.shift) { flags.insert(.shift) }
        if modifiers.contains(.option) { flags.insert(.option) }
        if modifiers.contains(.control) { flags.insert(.control) }
        return flags
    }

    /// Converts a `KeyCombo` into `NSMenuItem` keyEquivalent string and modifier mask.
    public static func menuKeyEquivalent(for combo: KeyCombo) -> (keyEquivalent: String, modifiers: NSEvent.ModifierFlags) {
        let mods = modifierFlags(from: combo.modifiers)
        let keyEquiv: String
        switch Int(combo.keyCode) {
        case kVK_ANSI_0: keyEquiv = "0"
        case kVK_ANSI_1: keyEquiv = "1"
        case kVK_ANSI_2: keyEquiv = "2"
        case kVK_ANSI_3: keyEquiv = "3"
        case kVK_ANSI_4: keyEquiv = "4"
        case kVK_ANSI_5: keyEquiv = "5"
        case kVK_ANSI_6: keyEquiv = "6"
        case kVK_ANSI_7: keyEquiv = "7"
        case kVK_ANSI_8: keyEquiv = "8"
        case kVK_ANSI_9: keyEquiv = "9"
        case kVK_ANSI_A: keyEquiv = "a"
        case kVK_ANSI_B: keyEquiv = "b"
        case kVK_ANSI_C: keyEquiv = "c"
        case kVK_ANSI_D: keyEquiv = "d"
        case kVK_ANSI_E: keyEquiv = "e"
        case kVK_ANSI_F: keyEquiv = "f"
        case kVK_ANSI_G: keyEquiv = "g"
        case kVK_ANSI_H: keyEquiv = "h"
        case kVK_ANSI_I: keyEquiv = "i"
        case kVK_ANSI_J: keyEquiv = "j"
        case kVK_ANSI_K: keyEquiv = "k"
        case kVK_ANSI_L: keyEquiv = "l"
        case kVK_ANSI_M: keyEquiv = "m"
        case kVK_ANSI_N: keyEquiv = "n"
        case kVK_ANSI_O: keyEquiv = "o"
        case kVK_ANSI_P: keyEquiv = "p"
        case kVK_ANSI_Q: keyEquiv = "q"
        case kVK_ANSI_R: keyEquiv = "r"
        case kVK_ANSI_S: keyEquiv = "s"
        case kVK_ANSI_T: keyEquiv = "t"
        case kVK_ANSI_U: keyEquiv = "u"
        case kVK_ANSI_V: keyEquiv = "v"
        case kVK_ANSI_W: keyEquiv = "w"
        case kVK_ANSI_X: keyEquiv = "x"
        case kVK_ANSI_Y: keyEquiv = "y"
        case kVK_ANSI_Z: keyEquiv = "z"
        case kVK_Space: keyEquiv = " "
        case kVK_Return: keyEquiv = "\r"
        case kVK_Tab: keyEquiv = "\t"
        case kVK_Delete: keyEquiv = "\u{8}"
        case kVK_F1: keyEquiv = String(UnicodeScalar(NSF1FunctionKey)!)
        case kVK_F2: keyEquiv = String(UnicodeScalar(NSF2FunctionKey)!)
        case kVK_F3: keyEquiv = String(UnicodeScalar(NSF3FunctionKey)!)
        case kVK_F4: keyEquiv = String(UnicodeScalar(NSF4FunctionKey)!)
        case kVK_F5: keyEquiv = String(UnicodeScalar(NSF5FunctionKey)!)
        case kVK_F6: keyEquiv = String(UnicodeScalar(NSF6FunctionKey)!)
        case kVK_F7: keyEquiv = String(UnicodeScalar(NSF7FunctionKey)!)
        case kVK_F8: keyEquiv = String(UnicodeScalar(NSF8FunctionKey)!)
        case kVK_F9: keyEquiv = String(UnicodeScalar(NSF9FunctionKey)!)
        case kVK_F10: keyEquiv = String(UnicodeScalar(NSF10FunctionKey)!)
        case kVK_F11: keyEquiv = String(UnicodeScalar(NSF11FunctionKey)!)
        case kVK_F12: keyEquiv = String(UnicodeScalar(NSF12FunctionKey)!)
        default:
            keyEquiv = ""
        }
        return (keyEquiv, mods)
    }

    /// Detects duplicate `KeyCombo` assignments across all `HotkeyAction`s.
    public static func conflictingActions(in mapping: [HotkeyAction: KeyCombo]) -> [HotkeyAction: [HotkeyAction]] {
        var byCombo: [KeyCombo: [HotkeyAction]] = [:]
        for (action, combo) in mapping {
            byCombo[combo, default: []].append(action)
        }
        var conflicts: [HotkeyAction: [HotkeyAction]] = [:]
        for (_, actions) in byCombo where actions.count > 1 {
            for action in actions {
                conflicts[action] = actions.filter { $0 != action }
            }
        }
        return conflicts
    }

    /// Builds a `KeyCombo` from a key event if valid for global shortcut registration.
    public static func keyCombo(from event: NSEvent) -> KeyCombo? {
        let combo = KeyCombo(
            keyCode: UInt32(event.keyCode),
            modifiers: keyModifiers(from: event.modifierFlags)
        )
        return isValidGlobalShortcut(combo) ? combo : nil
    }
}

// MARK: - Appearance Helper

enum BSAppearanceMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .system: return L10n.tr("appearance.system")
        case .light: return L10n.tr("appearance.light")
        case .dark: return L10n.tr("appearance.dark")
        }
    }

    static let defaultsKey = "com.jiest.ui.appearance"

    @MainActor
    static func loadCurrent() -> BSAppearanceMode {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
              let mode = BSAppearanceMode(rawValue: raw) else {
            return .system
        }
        return mode
    }

    @MainActor
    func apply() {
        UserDefaults.standard.set(rawValue, forKey: Self.defaultsKey)
        switch self {
        case .system:
            NSApp.appearance = nil
        case .light:
            NSApp.appearance = NSAppearance(named: .aqua)
        case .dark:
            NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }
}

// MARK: - BSColor <-> NSColor / SwiftUI Color Bridge

extension BSColor {
    static func from(nsColor: NSColor) -> BSColor {
        let converted = nsColor.usingColorSpace(.sRGB) ?? nsColor
        return BSColor(
            red: Double(converted.redComponent),
            green: Double(converted.greenComponent),
            blue: Double(converted.blueComponent),
            alpha: Double(converted.alphaComponent)
        )
    }

    static func from(swiftUIColor: Color) -> BSColor {
        from(nsColor: NSColor(swiftUIColor))
    }
}

// MARK: - AppKit Drag-Out File Promise Handle

/// AppKit NSView supporting drag-out via `NSFilePromiseProvider` for Editor, Quick Preview, Pinned Windows, and Library.
@MainActor
final class FilePromiseDragNSView: NSView, NSDraggingSource {
    var providerFactory: (@MainActor () -> (provider: NSFilePromiseProvider, previewImage: NSImage?)?)?
    var tooltipText: String = L10n.tr("editor.drag_out_default")
    var onClick: (@MainActor () -> Void)?
    private var mouseDownPoint: NSPoint?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
    }

    override func mouseUp(with event: NSEvent) {
        defer { mouseDownPoint = nil }
        let upPoint = convert(event.locationInWindow, from: nil)
        if let down = mouseDownPoint, hypot(upPoint.x - down.x, upPoint.y - down.y) < 4 {
            onClick?()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let factory = providerFactory else { return }
        let current = convert(event.locationInWindow, from: nil)
        if let down = mouseDownPoint, hypot(current.x - down.x, current.y - down.y) < 3 {
            return
        }
        mouseDownPoint = nil

        guard let payload = factory() else { return }
        let item = NSDraggingItem(pasteboardWriter: payload.provider)
        let previewSize = NSSize(width: 96, height: 64)
        let previewFrame = NSRect(
            x: current.x - previewSize.width / 2,
            y: current.y - previewSize.height / 2,
            width: previewSize.width,
            height: previewSize.height
        )
        let dragImg = payload.previewImage ?? NSImage(systemSymbolName: "photo", accessibilityDescription: L10n.tr("editor.size_description.image"))
        item.setDraggingFrame(previewFrame, contents: dragImg)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : [.copy, .generic]
    }
}

/// SwiftUI wrapper around `FilePromiseDragNSView` placing a crisp drag handle or invisible overlay.
struct DragOutOverlayRepresentable: NSViewRepresentable {
    let tooltip: String
    let providerFactory: @MainActor () -> (provider: NSFilePromiseProvider, previewImage: NSImage?)?
    var onClick: (@MainActor () -> Void)? = nil

    func makeNSView(context: Context) -> FilePromiseDragNSView {
        let view = FilePromiseDragNSView(frame: .zero)
        view.toolTip = tooltip
        view.providerFactory = providerFactory
        view.onClick = onClick
        return view
    }

    func updateNSView(_ nsView: FilePromiseDragNSView, context: Context) {
        nsView.toolTip = tooltip
        nsView.providerFactory = providerFactory
        nsView.onClick = onClick
    }
}

// MARK: - Reusable Crisp Toolbar Button Style

struct BSToolbarIconButtonStyle: ButtonStyle {
    var isSelected: Bool = false
    var isProminent: Bool = false
    var compact: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        BSToolbarIconButtonBody(
            configuration: configuration,
            isSelected: isSelected,
            isProminent: isProminent,
            compact: compact
        )
    }
}

private struct BSToolbarIconButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let isSelected: Bool
    let isProminent: Bool
    let compact: Bool

    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered: Bool = false

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall, style: .continuous)
    }

    var body: some View {
        configuration.label
            .padding(.horizontal, compact ? 5 : 7)
            .padding(.vertical, compact ? 4 : 5)
            .background(
                shape.fill(backgroundColor(isPressed: configuration.isPressed))
            )
            .overlay(
                shape.strokeBorder(borderColor, lineWidth: isSelected ? 1 : 0)
            )
            .foregroundStyle(foregroundColor)
            .contentShape(shape)
            .onHover { hovering in
                isHovered = hovering
            }
            .animation(.easeOut(duration: 0.10), value: isHovered)
    }

    private func backgroundColor(isPressed: Bool) -> Color {
        if isProminent {
            return Color.accentColor.opacity(isPressed ? 0.78 : (isHovered && isEnabled ? 1.0 : 0.92))
        }
        if isSelected {
            return Color.accentColor.opacity(isPressed ? 0.28 : (isHovered && isEnabled ? 0.23 : 0.18))
        }
        if isPressed {
            return Color.primary.opacity(0.12)
        }
        if isHovered && isEnabled {
            return Color.primary.opacity(0.07)
        }
        return Color.clear
    }

    private var borderColor: Color {
        isSelected ? Color.accentColor.opacity(0.55) : Color.clear
    }

    private var foregroundColor: Color {
        if isProminent { return .white }
        if isSelected { return .accentColor }
        return .primary
    }
}

/// Non-hit-testing AppKit view that registers a pointing-hand cursor rect on macOS 14.
@MainActor
private final class PointingHandCursorNSView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }
}

private struct PointingHandCursorRectView: NSViewRepresentable {
    func makeNSView(context: Context) -> PointingHandCursorNSView {
        PointingHandCursorNSView(frame: .zero)
    }

    func updateNSView(_ nsView: PointingHandCursorNSView, context: Context) {
        nsView.window?.invalidateCursorRects(for: nsView)
    }
}

extension View {
    /// Displays a pointing-hand cursor on hover without interfering with hit testing.
    @ViewBuilder
    func bsPointingHandCursor() -> some View {
        if #available(macOS 15.0, *) {
            self.pointerStyle(.link)
        } else {
            self.background(PointingHandCursorRectView())
        }
    }
}

/// Visual Effect View wrapper for crisp translucent macOS chrome.
struct BSVisualEffectView: NSViewRepresentable {
    var material: NSVisualEffectView.Material
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    var state: NSVisualEffectView.State = .followsWindowActiveState

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = state
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
        nsView.state = state
    }
}
