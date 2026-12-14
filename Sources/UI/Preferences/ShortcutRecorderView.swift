import AppKit
import Carbon.HIToolbox
import Foundation
import SwiftUI

// MARK: - Interactive Shortcut Recorder Control (`SPEC §12.1 & §13 Tab 3`)

/// AppKit key-capturing view backing the SwiftUI Shortcut Recorder.
@MainActor
final class ShortcutCaptureNSView: NSView {
    var isRecording: Bool = false {
        didSet {
            if isRecording {
                window?.makeFirstResponder(self)
            } else {
                onModifiersChanged?([])
            }
            needsDisplay = true
        }
    }
    var onRecordKeyCombo: (@MainActor (KeyCombo) -> Void)?
    var onClearShortcut: (@MainActor () -> Void)?
    var onStopRecording: (@MainActor () -> Void)?
    var onModifiersChanged: (@MainActor (KeyModifiers) -> Void)?

    override var acceptsFirstResponder: Bool { true }

    override func resignFirstResponder() -> Bool {
        if isRecording {
            isRecording = false
            onModifiersChanged?([])
            onStopRecording?()
        }
        return super.resignFirstResponder()
    }

    override func flagsChanged(with event: NSEvent) {
        guard isRecording else {
            super.flagsChanged(with: event)
            return
        }
        let mods = ShortcutFormatting.keyModifiers(from: event.modifierFlags)
        onModifiersChanged?(mods)
    }

    override func keyDown(with event: NSEvent) {
        guard isRecording else {
            super.keyDown(with: event)
            return
        }

        let code = Int(event.keyCode)
        let mods = ShortcutFormatting.keyModifiers(from: event.modifierFlags)

        // Escape without modifiers cancels recording
        if code == kVK_Escape && mods.isEmpty {
            isRecording = false
            onModifiersChanged?([])
            onStopRecording?()
            return
        }

        // Backspace / Delete without modifiers clears the assigned shortcut
        if (code == kVK_Delete || code == kVK_ForwardDelete) && mods.isEmpty {
            isRecording = false
            onModifiersChanged?([])
            onClearShortcut?()
            onStopRecording?()
            return
        }

        if let combo = ShortcutFormatting.keyCombo(from: event) {
            isRecording = false
            onModifiersChanged?([])
            onRecordKeyCombo?(combo)
            onStopRecording?()
        } else {
            NSSound.beep()
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isRecording else { return false }
        keyDown(with: event)
        return true
    }
}

private struct ShortcutCaptureBridge: NSViewRepresentable {
    @Binding var isRecording: Bool
    let onRecord: @MainActor (KeyCombo) -> Void
    let onClear: @MainActor () -> Void
    let onModifiersChanged: @MainActor (KeyModifiers) -> Void

    func makeNSView(context: Context) -> ShortcutCaptureNSView {
        let view = ShortcutCaptureNSView(frame: .zero)
        view.onRecordKeyCombo = onRecord
        view.onClearShortcut = onClear
        view.onModifiersChanged = onModifiersChanged
        view.onStopRecording = {
            isRecording = false
        }
        return view
    }

    func updateNSView(_ nsView: ShortcutCaptureNSView, context: Context) {
        nsView.onRecordKeyCombo = onRecord
        nsView.onClearShortcut = onClear
        nsView.onModifiersChanged = onModifiersChanged
        nsView.onStopRecording = {
            isRecording = false
        }
        if nsView.isRecording != isRecording {
            nsView.isRecording = isRecording
        }
    }
}

/// Interactive keyboard shortcut recorder pill with Clear button and live conflict/status indicators.
struct ShortcutRecorderPill: View {
    let combo: KeyCombo?
    var pendingCombo: KeyCombo? = nil
    let conflictDescription: String?
    var hasConflict: Bool = false
    var isRegistered: Bool = false
    var isRecordingExternal: Binding<Bool>? = nil
    let onSetCombo: (KeyCombo?) -> Void

    @State private var localIsRecording: Bool = false
    @State private var liveModifiers: KeyModifiers = []
    @ObservedObject private var localization = LocalizationManager.shared

    private var isRecording: Bool {
        isRecordingExternal?.wrappedValue ?? localIsRecording
    }

    private var activeRecordingBinding: Binding<Bool> {
        if let external = isRecordingExternal {
            return external
        }
        return $localIsRecording
    }

    private var effectiveHasConflict: Bool {
        hasConflict || conflictDescription != nil || pendingCombo != nil
    }

    var body: some View {
        HStack(spacing: 5) {
            if effectiveHasConflict {
                HStack(spacing: 3) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.orange)
                    if let conflictDescription, !conflictDescription.isEmpty {
                        Text(conflictDescription)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: 130, alignment: .trailing)
                    }
                }
                .help(conflictDescription ?? L10n.tr("preferences.hotkeys.recorder.conflict_help"))
            } else if combo != nil && isRegistered {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.green.opacity(0.85))
                    .help(L10n.tr("preferences.hotkeys.recorder.registered_help"))
            }

            ZStack {
                ShortcutCaptureBridge(
                    isRecording: activeRecordingBinding,
                    onRecord: { recorded in
                        liveModifiers = []
                        onSetCombo(recorded)
                    },
                    onClear: {
                        liveModifiers = []
                        onSetCombo(nil)
                    },
                    onModifiersChanged: { mods in
                        liveModifiers = mods
                    }
                )
                .frame(width: 1, height: 1)
                .opacity(0.01)

                Button {
                    liveModifiers = []
                    activeRecordingBinding.wrappedValue.toggle()
                } label: {
                    HStack(spacing: 4) {
                        if isRecording {
                            if !liveModifiers.isEmpty {
                                Text("\(liveModifiers.symbolString)…")
                                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(Color.accentColor)
                            } else {
                                Text(L10n.tr("preferences.hotkeys.recorder.press_keys"))
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(Color.accentColor)
                            }
                        } else if let pendingCombo {
                            Text(pendingCombo.displayString)
                                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.orange)
                        } else if let combo {
                            Text(combo.displayString)
                                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.primary)
                        } else {
                            Text(L10n.tr("preferences.hotkeys.recorder.placeholder"))
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .frame(minWidth: 116, minHeight: 24)
                    .padding(.horizontal, 8)
                    .background(
                        RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall, style: .continuous)
                            .fill(pillBackgroundColor)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall, style: .continuous)
                            .strokeBorder(pillBorderColor, lineWidth: isRecording ? 1.5 : 1)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall, style: .continuous))
                }
                .buttonStyle(.plain)
            }

            if combo != nil {
                Button {
                    liveModifiers = []
                    activeRecordingBinding.wrappedValue = false
                    onSetCombo(nil)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(L10n.tr("preferences.hotkeys.recorder.clear_help"))
            }
        }
    }

    private var pillBackgroundColor: Color {
        if isRecording {
            return Color.accentColor.opacity(0.14)
        }
        if effectiveHasConflict {
            return Color.orange.opacity(0.10)
        }
        return Color.primary.opacity(0.06)
    }

    private var pillBorderColor: Color {
        if isRecording {
            return Color.accentColor
        }
        if effectiveHasConflict {
            return Color.orange.opacity(0.75)
        }
        return Color.primary.opacity(0.14)
    }
}

// MARK: - System-Intercepted Shortcut Picker Popover

/// Compact button + popover letting users pick system-intercepted shortcuts (such as `⇧⌘3` / `⇧⌘4` / `⇧⌘5`)
/// or build any custom modifier + key combination manually even when macOS intercepts the keypress.
struct ShortcutComboPickerButton: View {
    let actionName: String
    let currentCombo: KeyCombo?
    let onSelectCombo: (KeyCombo) -> Void

    @State private var isPresented: Bool = false
    @State private var useCommand: Bool = true
    @State private var useShift: Bool = true
    @State private var useOption: Bool = false
    @State private var useControl: Bool = false
    @State private var selectedKeyCode: UInt32 = UInt32(kVK_ANSI_4)
    @ObservedObject private var localization = LocalizationManager.shared

    private var builtCombo: KeyCombo {
        var mods: KeyModifiers = []
        if useCommand { mods.insert(.command) }
        if useShift { mods.insert(.shift) }
        if useOption { mods.insert(.option) }
        if useControl { mods.insert(.control) }
        return KeyCombo(keyCode: selectedKeyCode, modifiers: mods)
    }

    private var isBuiltComboValid: Bool {
        ShortcutFormatting.isValidGlobalShortcut(builtCombo)
    }

    var body: some View {
        Button {
            syncBuilderFromCurrentCombo()
            isPresented.toggle()
        } label: {
            HStack(spacing: 3) {
                Text(L10n.tr("preferences.hotkeys.picker.button"))
                    .font(.system(size: 10.5, weight: .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .frame(height: 24)
            .fixedSize()
            .background(
                RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(L10n.tr("preferences.hotkeys.picker.button_help"))
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            popoverBody
                .environment(\.locale, localization.resolvedLanguage.locale)
        }
    }

    private var popoverBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.tr("preferences.hotkeys.picker.title", actionName))
                    .font(.system(size: 12.5, weight: .semibold))
                Text(L10n.tr("preferences.hotkeys.picker.subtitle"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.tr("preferences.hotkeys.picker.presets"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                    ForEach(PreferencesViewModel.quickShortcutPresets) { preset in
                        Button {
                            onSelectCombo(preset.combo)
                            isPresented = false
                        } label: {
                            HStack(spacing: 6) {
                                Text(preset.label)
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.primary)
                                    .fixedSize()
                                Text(preset.subtitle)
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall, style: .continuous)
                                    .fill(Color.primary.opacity(0.05))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .help("\(preset.label) — \(preset.subtitle)")
                    }
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.tr("preferences.hotkeys.picker.manual_builder"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)

                HStack(spacing: 6) {
                    modifierToggleChip("⌘ Cmd", isOn: $useCommand)
                    modifierToggleChip("⇧ Shift", isOn: $useShift)
                    modifierToggleChip("⌥ Opt", isOn: $useOption)
                    modifierToggleChip("⌃ Ctrl", isOn: $useControl)
                }

                HStack(spacing: 8) {
                    Text(L10n.tr("preferences.hotkeys.picker.key_label"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Picker(L10n.tr("preferences.hotkeys.picker.key_label"), selection: $selectedKeyCode) {
                        ForEach(PreferencesViewModel.manualKeyOptions) { option in
                            Text(option.label).tag(option.keyCode)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 104)
                    .id(localization.revision)

                    Spacer()

                    KeycapComboBadge(combo: builtCombo, compact: true)
                }

                if !isBuiltComboValid {
                    Text(L10n.tr("preferences.hotkeys.picker.modifier_required"))
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack {
                    Spacer()
                    Button(L10n.tr("common.cancel")) {
                        isPresented = false
                    }
                    .controlSize(.small)
                    .fixedSize()

                    Button(L10n.tr("preferences.hotkeys.picker.apply_and_check")) {
                        onSelectCombo(builtCombo)
                        isPresented = false
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .fixedSize()
                    .disabled(!isBuiltComboValid)
                }
            }
        }
        .padding(14)
        .frame(width: 390)
    }

    private func modifierToggleChip(_ title: String, isOn: Binding<Bool>) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            Text(title)
                .font(.system(size: 10.5, weight: isOn.wrappedValue ? .semibold : .regular))
                .foregroundStyle(isOn.wrappedValue ? Color.accentColor : Color.primary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isOn.wrappedValue ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.05))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(
                            isOn.wrappedValue ? Color.accentColor.opacity(0.6) : Color.primary.opacity(0.12),
                            lineWidth: 1
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func syncBuilderFromCurrentCombo() {
        if let combo = currentCombo {
            useCommand = combo.modifiers.contains(.command)
            useShift = combo.modifiers.contains(.shift)
            useOption = combo.modifiers.contains(.option)
            useControl = combo.modifiers.contains(.control)
            if PreferencesViewModel.manualKeyOptions.contains(where: { $0.keyCode == combo.keyCode }) {
                selectedKeyCode = combo.keyCode
            }
        } else {
            useCommand = true
            useShift = true
            useOption = false
            useControl = false
            selectedKeyCode = UInt32(kVK_ANSI_4)
        }
    }
}
