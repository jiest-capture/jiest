import AppKit
import Foundation
import SwiftUI

// MARK: - Color Helper & WCAG 2.1 / APCA Contrast Popover (SPEC §3.2 & §3.3)

struct ColorHelperPopoverView: View {
    @ObservedObject var viewModel: EditorViewModel
    @ObservedObject private var localization = LocalizationManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Current Sampled Color Header
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(viewModel.hoveredColor.swiftUIColor)
                    .frame(width: 40, height: 40)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.18), lineWidth: 1)
                    )

                VStack(alignment: .leading, spacing: 3) {
                    Text(viewModel.formattedHoveredColor)
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .textSelection(.enabled)
                    Text(L10n.tr("editor.color.hint"))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer()

                Button(L10n.tr("common.copy")) {
                    viewModel.copyHoveredPixelColor()
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .fixedSize(horizontal: true, vertical: false)
            }

            // Format Selector
            HStack {
                Text(L10n.tr("editor.color.format"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Picker(
                    L10n.tr("editor.color.format"),
                    selection: Binding(
                        get: { viewModel.colorFormat },
                        set: { viewModel.setColorFormat($0) }
                    )
                ) {
                    ForEach(ColorCopyFormat.allCases, id: \.self) { fmt in
                        Text(fmt.displayName).tag(fmt)
                    }
                }
                .labelsHidden()
                .frame(width: 136)
                .controlSize(.small)
                .id(localization.revision)
            }

            // Quick Color Actions
            VStack(alignment: .leading, spacing: 5) {
                quickShortcutRow(key: "Tab", description: L10n.tr("editor.color.shortcut.hovered")) {
                    viewModel.copyHoveredPixelColor()
                }
                quickShortcutRow(key: "⇧Tab", description: L10n.tr("editor.color.shortcut.darkest")) {
                    let pt = viewModel.session.hoveredDocumentPoint ?? CGPoint(
                        x: viewModel.session.document.baseImage.width / 2,
                        y: viewModel.session.document.baseImage.height / 2
                    )
                    viewModel.copyDarkestTextColor(around: pt)
                }
                quickShortcutRow(key: "C", description: L10n.tr("editor.color.shortcut.average")) {
                    viewModel.copyAverageSelectionColor()
                }
            }
            .padding(8)
            .background(
                RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
            )

            Divider()

            // WCAG 2.1 / APCA Contrast Checker
            contrastCheckerSection
        }
        .padding(14)
        .frame(width: 324)
        .environment(\.locale, localization.resolvedLanguage.locale)
    }

    private func quickShortcutRow(key: String, description: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(key)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Color.primary.opacity(0.1))
                    )
                Text(description)
                    .font(.system(size: 11))
                    .foregroundStyle(.primary)
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var contrastCheckerSection: some View {
        let result = viewModel.contrastResult
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L10n.tr("editor.color.contrast_checker"))
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Picker(
                    L10n.tr("editor.color.standard"),
                    selection: Binding(
                        get: { viewModel.contrastStandard },
                        set: { viewModel.setContrastStandard($0) }
                    )
                ) {
                    ForEach(ContrastStandard.allCases, id: \.self) { std in
                        Text(std.displayName).tag(std)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 140)
                .controlSize(.small)
                .id(localization.revision)
            }

            // Live Text-over-Background Preview + Option-Click Toggle
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Aa")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(viewModel.contrastForeground.swiftUIColor)
                    Text(L10n.tr("editor.color.sample_text"))
                        .font(.system(size: 10, weight: .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .foregroundStyle(viewModel.contrastForeground.swiftUIColor)
                }
                .frame(width: 80, height: 48)
                .background(
                    RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall, style: .continuous)
                        .fill(viewModel.contrastBackground.swiftUIColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.15), lineWidth: 1)
                )

                VStack(alignment: .leading, spacing: 4) {
                    if viewModel.contrastStandard == .wcag21 {
                        Text(String(format: "%.2f : 1", result.wcagRatio))
                            .font(.system(size: 18, weight: .bold, design: .monospaced))
                        HStack(spacing: 4) {
                            gradeBadge(L10n.tr("editor.color.grade.aa_lg"), passes: result.passesAALarge)
                            gradeBadge(L10n.tr("contrast.rating.aa"), passes: result.passesAANormal)
                            gradeBadge(L10n.tr("contrast.rating.aaa"), passes: result.passesAAA)
                        }
                    } else {
                        Text(result.apcaSummary)
                            .font(.system(size: 18, weight: .bold, design: .monospaced))
                        Text(viewModel.apcaReadabilityLabel)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(abs(result.apcaLc) >= 60 ? .green : .orange)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
                .padding(.horizontal, 6)
                .background(
                    RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall, style: .continuous)
                        .fill(Color.primary.opacity(0.04))
                )
                .contentShape(Rectangle())
                .onTapGesture {
                    if NSEvent.modifierFlags.contains(.option) {
                        viewModel.toggleContrastStandard()
                    } else {
                        viewModel.toggleContrastStandard()
                    }
                }
                .help(L10n.tr("editor.color.toggle_standard_help"))
            }

            // Foreground & Background Pickers
            HStack(spacing: 8) {
                colorPairControl(
                    title: L10n.tr("editor.color.foreground"),
                    color: Binding(
                        get: { viewModel.contrastForeground.swiftUIColor },
                        set: { viewModel.contrastForeground = BSColor.from(swiftUIColor: $0) }
                    ),
                    hex: viewModel.contrastForeground.hexString
                ) {
                    viewModel.contrastForeground = viewModel.hoveredColor
                }

                Button {
                    viewModel.swapContrastColors()
                } label: {
                    Image(systemName: "arrow.left.arrow.right")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(BSToolbarIconButtonStyle(compact: true))
                .help(L10n.tr("editor.color.swap_help"))

                colorPairControl(
                    title: L10n.tr("editor.color.background"),
                    color: Binding(
                        get: { viewModel.contrastBackground.swiftUIColor },
                        set: { viewModel.contrastBackground = BSColor.from(swiftUIColor: $0) }
                    ),
                    hex: viewModel.contrastBackground.hexString
                ) {
                    viewModel.contrastBackground = viewModel.hoveredColor
                }
            }

            Text(L10n.tr("editor.color.tip"))
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func gradeBadge(_ label: String, passes: Bool) -> some View {
        Text(label)
            .font(.system(size: 9, weight: .bold))
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(
                Capsule()
                    .fill((passes ? Color.green : Color.red).opacity(0.18))
            )
            .foregroundStyle(passes ? Color.green : Color.red)
    }

    private func colorPairControl(
        title: String,
        color: Binding<Color>,
        hex: String,
        onUseSampled: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button(L10n.tr("editor.color.pick")) { onUseSampled() }
                    .font(.system(size: 9))
                    .buttonStyle(.link)
                    .fixedSize(horizontal: true, vertical: false)
            }
            HStack(spacing: 6) {
                ColorPicker("", selection: color, supportsOpacity: false)
                    .labelsHidden()
                    .frame(width: 24)
                Text(hex)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.primary)
            }
        }
        .padding(6)
        .background(
            RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
    }
}

// MARK: - Zoom Popover (SPEC §4.1 & §4.2)

struct ZoomPopoverView: View {
    @ObservedObject var viewModel: EditorViewModel
    @ObservedObject private var localization = LocalizationManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L10n.tr("editor.zoom.title"))
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Text(viewModel.formattedZoomPercentage)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 6) {
                Button {
                    viewModel.zoomOut()
                } label: {
                    Image(systemName: "minus.magnifyingglass")
                }
                .buttonStyle(BSToolbarIconButtonStyle(compact: true))
                .help(L10n.tr("editor.zoom.out_help"))

                Slider(
                    value: Binding(
                        get: { Double(viewModel.zoomLevel) },
                        set: { viewModel.setZoomLevel(CGFloat($0)) }
                    ),
                    in: 0.1...8.0
                )
                .controlSize(.small)

                Button {
                    viewModel.zoomIn()
                } label: {
                    Image(systemName: "plus.magnifyingglass")
                }
                .buttonStyle(BSToolbarIconButtonStyle(compact: true))
                .help(L10n.tr("editor.zoom.in_help"))
            }

            HStack(spacing: 6) {
                Button(L10n.tr("editor.zoom.fit")) {
                    viewModel.zoomToFit()
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                Button(L10n.tr("editor.zoom.actual")) {
                    viewModel.zoomToActualSize()
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                Button(L10n.tr("editor.zoom.selection")) {
                    viewModel.zoomToSelection()
                }
                .lineLimit(1)
                .disabled(viewModel.activeSelectionRect == nil)
                .frame(maxWidth: .infinity)
            }
            .controlSize(.small)
        }
        .padding(12)
        .frame(width: 268)
        .environment(\.locale, localization.resolvedLanguage.locale)
    }
}

// MARK: - Resize & PX/PT Popover (SPEC §4.3)

struct ResizePopoverView: View {
    @ObservedObject var viewModel: EditorViewModel
    @ObservedObject private var localization = LocalizationManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L10n.tr("editor.resize.title"))
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Picker(
                    L10n.tr("editor.sub.units"),
                    selection: Binding(
                        get: { viewModel.measurementUnit },
                        set: { viewModel.setMeasurementUnit($0) }
                    )
                ) {
                    Text(L10n.tr("common.pixels_unit_short")).tag(MeasurementUnit.pixels)
                    Text(L10n.tr("common.points_unit_short")).tag(MeasurementUnit.points)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 82)
                .controlSize(.small)
                .id(localization.revision)
                .help(L10n.tr("editor.resize.unit_help"))
            }

            // Quick Scale Presets (25%, 33%, 50%, 1x, 2x, 4x)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 48), spacing: 5)], spacing: 5) {
                ForEach(ResizePreset.allCases, id: \.self) { preset in
                    Button(preset.displayName) {
                        viewModel.applyResizePreset(preset)
                    }
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
                }
            }

            Divider()

            // Custom W x H px inputs with aspect lock
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.tr("editor.resize.width_px"))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    TextField(
                        L10n.tr("editor.resize.width"),
                        text: Binding(
                            get: { viewModel.resizeWidthText },
                            set: { viewModel.updateResizeWidth($0) }
                        )
                    )
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .font(.system(size: 12, design: .monospaced))
                }

                Button {
                    viewModel.lockAspectRatio.toggle()
                } label: {
                    Image(systemName: viewModel.lockAspectRatio ? "link" : "link.badge.plus")
                        .font(.system(size: 12))
                }
                .buttonStyle(BSToolbarIconButtonStyle(isSelected: viewModel.lockAspectRatio, compact: true))
                .padding(.top, 14)
                .help(L10n.tr(viewModel.lockAspectRatio ? "editor.resize.aspect_locked_help" : "editor.resize.aspect_unlocked_help"))

                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.tr("editor.resize.height_px"))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    TextField(
                        L10n.tr("editor.resize.height"),
                        text: Binding(
                            get: { viewModel.resizeHeightText },
                            set: { viewModel.updateResizeHeight($0) }
                        )
                    )
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .font(.system(size: 12, design: .monospaced))
                }
            }

            Toggle(
                L10n.tr("editor.resize.show_points"),
                isOn: Binding(
                    get: { viewModel.measurementUnit == .points },
                    set: { viewModel.setMeasurementUnit($0 ? .points : .pixels) }
                )
            )
            .font(.system(size: 11))
            .toggleStyle(.checkbox)

            HStack {
                Spacer()
                Button(L10n.tr("editor.resize.button")) {
                    viewModel.applyCustomResize()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(12)
        .frame(width: 276)
        .environment(\.locale, localization.resolvedLanguage.locale)
    }
}
