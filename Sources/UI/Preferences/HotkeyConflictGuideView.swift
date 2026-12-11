import AppKit
import Foundation
import SwiftUI

// MARK: - Step-by-Step Hotkey Conflict & Unbind Tutorial Sheet

/// Native macOS sheet guiding users to inspect, automatically unbind, or manually release
/// a conflicting keyboard shortcut (macOS system shortcut, internal Jiest action, or external app).
struct HotkeyConflictGuideView: View {
    @ObservedObject var viewModel: PreferencesViewModel
    let context: HotkeyConflictGuideContext

    @ObservedObject private var localization = LocalizationManager.shared
    @Environment(\.dismiss) private var dismiss

    private var conflict: HotkeyConflict { context.conflict }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            headerSection

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    sourceSummaryCard

                    if let reason = context.manualFallbackReason, !reason.isEmpty {
                        manualNoticeBanner(reason)
                    }

                    tutorialStepsCard
                }
                .padding(.vertical, 2)
            }

            Divider()

            footerActions
        }
        .padding(20)
        .frame(minWidth: 620, idealWidth: 660, minHeight: 520, idealHeight: 560)
        .environment(\.locale, localization.resolvedLanguage.locale)
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                Circle()
                    .fill(accentTint.opacity(0.16))
                    .frame(width: 40, height: 40)
                Image(systemName: headerSymbolName)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(accentTint)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.tr("preferences.hotkeys.guide.title"))
                    .font(.system(size: 15, weight: .semibold))
                Text(L10n.tr("preferences.hotkeys.guide.target_action", context.targetAction.displayName))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            KeycapComboBadge(combo: conflict.combo)
                .fixedSize()
        }
    }

    // MARK: - Source Summary Card

    private var sourceSummaryCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(sourceCategoryBadge)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(accentTint)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        Capsule()
                            .fill(accentTint.opacity(0.14))
                    )

                Spacer()

                if conflict.canAutoUnbind {
                    Label(L10n.tr("preferences.hotkeys.guide.can_auto_unbind"), systemImage: "bolt.fill")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.green)
                } else {
                    Label(L10n.tr("preferences.hotkeys.guide.manual_unbind_required"), systemImage: "hand.raised.fill")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.orange)
                }
            }

            Text(ownerHeadline)
                .font(.system(size: 13, weight: .semibold))

            if !conflict.detail.isEmpty {
                Text(conflict.detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if case let .macOSSystemShortcut(_, _, _, settingsPath) = conflict.source, !settingsPath.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Text(settingsPath)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall, style: .continuous)
                        .fill(Color.primary.opacity(0.05))
                )
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: BSTheme.cornerRadiusMedium, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: BSTheme.cornerRadiusMedium, style: .continuous)
                .strokeBorder(accentTint.opacity(0.28), lineWidth: 1)
        )
    }

    // MARK: - Manual Fallback / Re-check Notice

    private func manualNoticeBanner(_ reason: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(.orange)
                .padding(.top, 1)
            Text(reason)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall + 2, style: .continuous)
                .fill(Color.orange.opacity(0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall + 2, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
        )
    }

    // MARK: - Numbered Tutorial Steps

    private var tutorialStepsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.tr("preferences.hotkeys.guide.steps_title"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 10) {
                let steps = context.effectiveTutorialSteps
                if steps.isEmpty {
                    Text(L10n.tr("preferences.hotkeys.guide.steps_empty"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                        HStack(alignment: .top, spacing: 10) {
                            Text("\(index + 1)")
                                .font(.system(size: 11, weight: .bold, design: .rounded))
                                .foregroundStyle(.white)
                                .frame(width: 20, height: 20)
                                .background(Circle().fill(Color.accentColor))

                            Text(step)
                                .font(.system(size: 12))
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.top, 1)
                        }
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: BSTheme.cornerRadiusMedium, style: .continuous)
                    .fill(Color.primary.opacity(0.035))
            )
            .overlay(
                RoundedRectangle(cornerRadius: BSTheme.cornerRadiusMedium, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1)
            )
        }
    }

    // MARK: - Footer Direct Action Bar

    private var footerActions: some View {
        HStack(spacing: 8) {
            switch conflict.source {
            case .internalAction:
                Button {
                    viewModel.resolveInternalConflictAndAssign(
                        action: context.targetAction,
                        conflict: conflict
                    )
                    dismiss()
                } label: {
                    Label(L10n.tr("preferences.hotkeys.action.unbind_replace"), systemImage: "arrow.triangle.swap")
                        .lineLimit(1)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .fixedSize()

            case .macOSSystemShortcut:
                if conflict.canAutoUnbind {
                    Button {
                        Task {
                            let result = await viewModel.unbindSystemConflictAndAssign(
                                conflict: conflict,
                                for: context.targetAction
                            )
                            if case .success = result {
                                dismiss()
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            if viewModel.isPerformingUnbind {
                                ProgressView()
                                    .controlSize(.small)
                                    .scaleEffect(0.75)
                            } else {
                                Image(systemName: "bolt.fill")
                            }
                            Text(L10n.tr("preferences.hotkeys.action.auto_unbind"))
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(viewModel.isPerformingUnbind)
                    .controlSize(.regular)
                    .fixedSize()
                    .help(L10n.tr("preferences.hotkeys.guide.auto_unbind_help"))
                }

                Button(L10n.tr("preferences.hotkeys.open_system_settings")) {
                    viewModel.openSystemKeyboardShortcutsSettings(url: context.effectiveSettingsURL)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .lineLimit(1)
                .fixedSize()

            case .externalApp:
                Button(L10n.tr("preferences.hotkeys.open_system_settings")) {
                    viewModel.openSystemKeyboardShortcutsSettings(url: context.effectiveSettingsURL)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .lineLimit(1)
                .fixedSize()
            }

            Spacer(minLength: 8)

            if case .internalAction = conflict.source {
                // Internal conflict resolves immediately above; no manual re-check needed.
            } else {
                Button(L10n.tr("preferences.hotkeys.action.recheck")) {
                    let resolved = viewModel.recheckConflictAndRetry(
                        for: context.targetAction,
                        targetCombo: conflict.combo
                    )
                    if resolved {
                        dismiss()
                    }
                }
                .buttonStyle(.bordered)
                .disabled(viewModel.isPerformingUnbind)
                .controlSize(.regular)
                .lineLimit(1)
                .fixedSize()
                .help(L10n.tr("preferences.hotkeys.action.recheck_help"))
            }

            Button(L10n.tr("common.close")) {
                viewModel.dismissConflictGuide()
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
            .controlSize(.regular)
            .lineLimit(1)
            .fixedSize()
        }
    }

    // MARK: - Formatting Helpers

    private var accentTint: Color {
        switch conflict.source {
        case .internalAction:
            return .orange
        case .macOSSystemShortcut:
            return .orange
        case .externalApp:
            return .red
        }
    }

    private var headerSymbolName: String {
        switch conflict.source {
        case .internalAction:
            return "arrow.triangle.2.circlepath"
        case .macOSSystemShortcut:
            return "macwindow.badge.plus"
        case .externalApp:
            return "exclamationmark.triangle.fill"
        }
    }

    private var sourceCategoryBadge: String {
        switch conflict.source {
        case .internalAction:
            return L10n.tr("preferences.hotkeys.guide.badge.internal")
        case let .macOSSystemShortcut(_, _, category, _):
            return L10n.tr("preferences.hotkeys.guide.badge.macos", category)
        case .externalApp:
            return L10n.tr("preferences.hotkeys.guide.badge.external")
        }
    }

    private var ownerHeadline: String {
        switch conflict.source {
        case let .internalAction(other):
            return L10n.tr("preferences.hotkeys.guide.headline.internal", conflict.combo.displayString, other.displayName)
        case let .macOSSystemShortcut(_, name, _, _):
            return L10n.tr("preferences.hotkeys.guide.headline.macos", conflict.combo.displayString, name)
        case let .externalApp(suspectedAppName, osStatus):
            if let suspectedAppName, !suspectedAppName.isEmpty {
                return L10n.tr("preferences.hotkeys.guide.headline.external_named", conflict.combo.displayString, suspectedAppName, Int32(osStatus))
            }
            return L10n.tr("preferences.hotkeys.guide.headline.external_unknown", conflict.combo.displayString, Int32(osStatus))
        }
    }
}

// MARK: - Styled macOS Keycap Combo Badge

/// Renders a `KeyCombo` as crisp macOS keycap chips (e.g., `[⇧] [⌘] [4]`).
struct KeycapComboBadge: View {
    let combo: KeyCombo
    var compact: Bool = false

    private var tokens: [String] {
        var parts: [String] = []
        if combo.modifiers.contains(.control) { parts.append("⌃") }
        if combo.modifiers.contains(.option) { parts.append("⌥") }
        if combo.modifiers.contains(.shift) { parts.append("⇧") }
        if combo.modifiers.contains(.command) { parts.append("⌘") }

        let full = combo.displayString
        let modPrefix = parts.joined()
        if full.hasPrefix(modPrefix) {
            let keyPart = String(full.dropFirst(modPrefix.count))
            if !keyPart.isEmpty {
                parts.append(keyPart)
            }
        } else if !full.isEmpty {
            return [full]
        }
        return parts
    }

    var body: some View {
        HStack(spacing: compact ? 2 : 4) {
            ForEach(Array(tokens.enumerated()), id: \.offset) { _, token in
                Text(token)
                    .font(.system(size: compact ? 10.5 : 12.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)
                    .frame(minWidth: compact ? 18 : 24, minHeight: compact ? 18 : 24)
                    .padding(.horizontal, compact ? 4 : 5)
                    .background(
                        RoundedRectangle(cornerRadius: compact ? 4 : 6, style: .continuous)
                            .fill(Color.primary.opacity(0.08))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: compact ? 4 : 6, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.18), lineWidth: 1)
                    )
            }
        }
    }
}
