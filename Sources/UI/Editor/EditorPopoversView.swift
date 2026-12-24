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
        .frame(width: BSTheme.editorPopoverWidthMedium)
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
                        viewModel.copyContrastRatio()
                    } else {
                        viewModel.toggleContrastStandard()
                    }
                }
                .help(L10n.tr("editor.color.toggle_or_copy_ratio_help"))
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
                        get: { EditorViewModel.zoomLevelToLogSlider(viewModel.zoomLevel) },
                        set: { viewModel.setZoomLevel(EditorViewModel.logSliderToZoomLevel($0)) }
                    ),
                    in: EditorViewModel.zoomLogMin...EditorViewModel.zoomLogMax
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

            HStack(spacing: 4) {
                ForEach([CGFloat(0.5), 1.0, 2.0, 4.0], id: \.self) { preset in
                    let isActive = abs(viewModel.zoomLevel - preset) < 0.02
                    Button("\(Int((preset * 100).rounded()))%") {
                        viewModel.setZoomLevel(preset)
                    }
                    .buttonStyle(BSToolbarIconButtonStyle(isSelected: isActive, compact: true))
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .frame(maxWidth: .infinity)
                }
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
        .frame(width: BSTheme.editorPopoverWidthSmall)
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
        .frame(width: BSTheme.editorPopoverWidthSmall)
        .environment(\.locale, localization.resolvedLanguage.locale)
    }
}

// MARK: - Auto-Redaction PII Scanner Popover

struct AutoRedactionPopoverView: View {
    @ObservedObject var viewModel: EditorViewModel
    @ObservedObject private var localization = LocalizationManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(L10n.tr("editor.redact.title"), systemImage: "eye.slash.fill")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                if viewModel.isScanningRedaction {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            if viewModel.isScanningRedaction && viewModel.lastDetectedSensitiveRegions.isEmpty {
                Text(L10n.tr("editor.redact.scanning"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 6)
            } else if viewModel.scanFailed {
                Text(L10n.tr("redact.output_changed"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if viewModel.lastDetectedSensitiveRegions.isEmpty {
                Text(L10n.tr("editor.redact.empty_hint"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                HStack(spacing: 8) {
                    Button(
                        L10n.tr(
                            viewModel.allRedactionRegionsSelected
                                ? "editor.redact.deselect_all"
                                : "editor.redact.select_all"
                        )
                    ) {
                        viewModel.setAllRedactionRegionsSelected(!viewModel.allRedactionRegionsSelected)
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 11))
                    .disabled(viewModel.isScanningRedaction)

                    Spacer()

                    Text(
                        L10n.tr(
                            "editor.redact.selected_count",
                            viewModel.selectedRedactionRegions.count,
                            viewModel.lastDetectedSensitiveRegions.count
                        )
                    )
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(viewModel.lastDetectedSensitiveRegions) { region in
                            HStack(spacing: 8) {
                                Toggle(
                                    isOn: Binding(
                                        get: { viewModel.selectedRedactionRegionIDs.contains(region.id) },
                                        set: { _ in viewModel.toggleRedactionRegionSelection(region.id) }
                                    )
                                ) {
                                    EmptyView()
                                }
                                .labelsHidden()
                                .toggleStyle(.checkbox)
                                .controlSize(.small)

                                Text(region.kind.displayName)
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(Color.orange.opacity(0.18)))
                                    .foregroundStyle(.orange)
                                    .fixedSize()

                                Text(region.matchedPreview ?? region.kind.displayName)
                                    .font(.system(size: 11, design: .monospaced))
                                    .lineLimit(1)
                                    .truncationMode(.middle)

                                Spacer()

                                Button(L10n.tr("editor.redact.apply_single")) {
                                    viewModel.applyRedaction(for: [region])
                                }
                                .controlSize(.mini)
                                .buttonStyle(.bordered)
                                .disabled(viewModel.isScanningRedaction)
                            }
                        }
                    }
                }
                .frame(height: min(CGFloat(viewModel.lastDetectedSensitiveRegions.count) * 26, 170))
            }

            HStack(spacing: 8) {
                Button(
                    L10n.tr(
                        viewModel.lastDetectedSensitiveRegions.isEmpty
                            ? "editor.redact.scan_now"
                            : "editor.redact.rescan"
                    )
                ) {
                    viewModel.scanSensitiveRegions()
                }
                .controlSize(.small)
                .disabled(viewModel.isScanningRedaction)

                Spacer()

                if !viewModel.lastDetectedSensitiveRegions.isEmpty {
                    if viewModel.selectedRedactionRegions.isEmpty {
                        Button(L10n.tr("redact.dismiss_remaining")) {
                            viewModel.dismissRemainingMatches()
                        }
                        .controlSize(.small)
                        .disabled(viewModel.isScanningRedaction)
                    } else {
                        Button(
                            L10n.tr(
                                "editor.redact.apply_selected",
                                viewModel.selectedRedactionRegions.count
                            )
                        ) {
                            viewModel.applySelectedRedactions()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(viewModel.isScanningRedaction)
                    }
                }
            }
        }
        .padding(12)
        .frame(width: BSTheme.editorPopoverWidthMedium)
        .environment(\.locale, localization.resolvedLanguage.locale)
        .onAppear {
            if viewModel.lastDetectedSensitiveRegions.isEmpty && !viewModel.isScanningRedaction {
                viewModel.scanSensitiveRegions()
            }
        }
    }
}

// MARK: - Structured OCR Preview Popover

struct StructuredOCRPopoverView: View {
    @ObservedObject var viewModel: EditorViewModel
    @ObservedObject private var localization = LocalizationManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(L10n.tr("editor.structured_ocr.title"), systemImage: "tablecells")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                if viewModel.isRunningStructuredOCR {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            Picker(L10n.tr("editor.structured_ocr.mode"), selection: $viewModel.structuredOCRMode) {
                Text(L10n.tr("editor.structured_ocr.mode.table")).tag(StructuredOCRMode.markdownTable)
                Text(L10n.tr("editor.structured_ocr.mode.code")).tag(StructuredOCRMode.codeBlock)
                Text(L10n.tr("editor.structured_ocr.mode.plain")).tag(StructuredOCRMode.plainText)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)
            .onChange(of: viewModel.structuredOCRMode) { _, mode in
                viewModel.runStructuredOCRPreview(mode: mode)
            }

            if let result = viewModel.lastStructuredOCRResult {
                ScrollView {
                    Text(result.formattedText.isEmpty ? L10n.tr("editor.structured_ocr.no_text") : result.formattedText)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(6)
                }
                .frame(height: 160)
                .background(
                    RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall, style: .continuous)
                        .fill(Color.primary.opacity(0.05))
                )
            } else if viewModel.isRunningStructuredOCR {
                Text(L10n.tr("editor.structured_ocr.running"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(height: 70, alignment: .center)
            } else {
                Text(L10n.tr("editor.structured_ocr.empty_hint"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(height: 70, alignment: .center)
            }

            HStack {
                Button(L10n.tr("editor.structured_ocr.run")) {
                    viewModel.runStructuredOCRPreview(mode: viewModel.structuredOCRMode)
                }
                .controlSize(.small)
                .disabled(viewModel.isRunningStructuredOCR)

                Spacer()

                Button(L10n.tr("editor.structured_ocr.copy")) {
                    viewModel.copyLastStructuredOCR()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(viewModel.lastStructuredOCRResult?.formattedText.isEmpty ?? true)
            }
        }
        .padding(12)
        .frame(width: BSTheme.editorPopoverWidthMedium)
        .environment(\.locale, localization.resolvedLanguage.locale)
        .onAppear {
            if viewModel.lastStructuredOCRResult == nil && !viewModel.isRunningStructuredOCR {
                viewModel.runStructuredOCRPreview(mode: viewModel.structuredOCRMode)
            }
        }
    }
}


// MARK: - Export & Save Popover

struct ExportPopoverView: View {
    @ObservedObject var viewModel: EditorViewModel
    @ObservedObject private var localization = LocalizationManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.tr("editor.export.title"))
                .font(.system(size: 12, weight: .semibold))

            VStack(spacing: 4) {
                exportActionRow(
                    title: L10n.tr("editor.export.save_default"),
                    systemImage: "square.and.arrow.down",
                    isProminent: true
                ) {
                    viewModel.isExportPopoverPresented = false
                    viewModel.saveImage()
                }

                exportActionRow(
                    title: L10n.tr("editor.export.save_as"),
                    systemImage: "square.and.arrow.down.on.square"
                ) {
                    viewModel.isExportPopoverPresented = false
                    viewModel.saveImageAs()
                }
            }

            Divider()

            Text(L10n.tr("editor.export.formats"))
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                exportFormatButton(L10n.tr("editor.export.png")) {
                    viewModel.isExportPopoverPresented = false
                    viewModel.saveImage(formatOverride: .png)
                }
                exportFormatButton(L10n.tr("editor.export.jpeg")) {
                    viewModel.isExportPopoverPresented = false
                    viewModel.saveImage(formatOverride: .jpeg)
                }
                exportFormatButton(L10n.tr("editor.export.webp")) {
                    viewModel.isExportPopoverPresented = false
                    viewModel.saveImage(formatOverride: .webp)
                }
                exportFormatButton(L10n.tr("editor.export.vector_pdf")) {
                    viewModel.isExportPopoverPresented = false
                    viewModel.exportVectorPDF()
                }
            }

            Divider()

            HStack(spacing: 6) {
                Button {
                    viewModel.isExportPopoverPresented = false
                    viewModel.copyBase64()
                } label: {
                    Label(L10n.tr("main_menu.file.copy_base64"), systemImage: "chevron.left.forwardslash.chevron.right")
                        .font(.system(size: 11))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.small)

                Button {
                    viewModel.isExportPopoverPresented = false
                    viewModel.printCurrentImage()
                } label: {
                    Label(L10n.tr("main_menu.file.print"), systemImage: "printer")
                        .font(.system(size: 11))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.small)
            }
        }
        .padding(12)
        .frame(width: BSTheme.editorPopoverWidthSmall)
        .environment(\.locale, localization.resolvedLanguage.locale)
    }

    private func exportActionRow(
        title: String,
        systemImage: String,
        isProminent: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.system(size: 11.5, weight: .medium))
                    .frame(width: 16)
                Text(title)
                    .font(.system(size: 11.5, weight: isProminent ? .semibold : .regular))
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(BSToolbarIconButtonStyle(isProminent: isProminent, compact: true))
    }

    private func exportFormatButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .controlSize(.small)
            .lineLimit(1)
            .frame(maxWidth: .infinity)
    }
}

// MARK: - Unredacted Copy Risk Confirmation Popover

struct UnredactedCopyConfirmPopoverView: View {
    @ObservedObject var viewModel: EditorViewModel
    @ObservedObject private var localization = LocalizationManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.orange)
                Text(L10n.tr("editor.unredacted_copy.title"))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)
            }

            Text(L10n.tr("editor.unredacted_copy.message"))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Toggle(isOn: $viewModel.hasAcknowledgedUnredactedRisk) {
                Text(L10n.tr("editor.unredacted_copy.ack_checkbox"))
                    .font(.system(size: 12))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .toggleStyle(.checkbox)

            Divider()

            HStack(spacing: 8) {
                Spacer(minLength: 0)

                Button(L10n.tr("common.cancel")) {
                    viewModel.cancelUnredactedCopyPopover()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)

                Button(L10n.tr("editor.unredacted_copy.confirm_button")) {
                    viewModel.confirmUnredactedFinishAndCopy()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .keyboardShortcut(.defaultAction)
                .disabled(!viewModel.hasAcknowledgedUnredactedRisk)
            }
        }
        .padding(14)
        .frame(width: 320)
        .environment(\.locale, localization.resolvedLanguage.locale)
        .onDisappear {
            viewModel.hasAcknowledgedUnredactedRisk = false
        }
    }
}
