import AppKit
import Foundation
import SwiftUI

/// Non-destructive Jiest Backdrop / Beautifier Inspector panel (SPEC §6).
/// Supports Solid, Colormix (Mesh/Vertical/Diagonal/Radial + From/To + Reverse + Randomize),
/// Image (Presets + Custom File + Blur 0..7), all 5 geometry sliders (0..20),
/// all 10 aspect ratio presets, Auto-Crop, Remove, and Done.
struct BackdropInspectorView: View {
    @ObservedObject var viewModel: EditorViewModel
    @ObservedObject private var localization = LocalizationManager.shared

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().opacity(0.6)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    presetSection
                    Divider().opacity(0.5)
                    modeSection
                    Divider().opacity(0.5)
                    mockupFrameSection
                    Divider().opacity(0.5)
                    geometrySlidersSection
                    Divider().opacity(0.5)
                    aspectRatioSection
                }
                .padding(12)
            }

            Divider().opacity(0.6)
            footerBar
        }
        .frame(width: BSTheme.backdropInspectorWidth)
        .background(BSVisualEffectView(material: .sidebar, blendingMode: .withinWindow))
        .environment(\.locale, localization.resolvedLanguage.locale)
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "rectangle.inset.filled")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.accentColor)
            Text(L10n.tr("backdrop.title"))
                .font(.system(size: 13, weight: .semibold))
            Spacer()
            Toggle(
                "",
                isOn: Binding(
                    get: { viewModel.backdrop.isEnabled },
                    set: { enabled in viewModel.updateBackdrop { $0.isEnabled = enabled } }
                )
            )
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private var presetSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.tr("backdrop.presets"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            ForEach(viewModel.preferencesStore.preferences.backdropPresets) { preset in
                Button(preset.name) { viewModel.applyBackdropPreset(preset) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            Button(L10n.tr("backdrop.save_preset")) {
                viewModel.saveCurrentBackdropPreset(named: L10n.tr("backdrop.custom_preset"))
            }
            .buttonStyle(.borderless)
            .font(.system(size: 11))
            if !viewModel.preferencesStore.preferences.annotationStylePresets.isEmpty {
                Text(L10n.tr("editor.style_presets"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                ForEach(viewModel.preferencesStore.preferences.annotationStylePresets) { preset in
                    Button(preset.name) { viewModel.applyAnnotationStylePreset(preset) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
            Button(L10n.tr("editor.save_style_preset")) {
                viewModel.saveCurrentAnnotationStylePreset(named: L10n.tr("editor.custom_style_preset"))
            }
            .buttonStyle(.borderless)
            .font(.system(size: 11))
        }
    }

    // MARK: - Background Mode Tabs (Solid / Colormix / Image)

    private var modeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker(
                L10n.tr("backdrop.mode.label"),
                selection: Binding(
                    get: { viewModel.backdrop.mode },
                    set: { mode in
                        viewModel.updateBackdrop {
                            $0.isEnabled = true
                            $0.mode = mode
                        }
                    }
                )
            ) {
                Text(L10n.tr("backdrop.mode.solid")).tag(BackdropMode.solid)
                Text(L10n.tr("backdrop.mode.colormix")).tag(BackdropMode.colormix)
                Text(L10n.tr("backdrop.mode.image")).tag(BackdropMode.image)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)
            .id(localization.revision)

            switch viewModel.backdrop.mode {
            case .solid:
                solidModeControls
            case .colormix:
                colormixModeControls
            case .image:
                imageModeControls
            }
        }
    }

    private var solidModeControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 6), spacing: 6) {
                ForEach(BSTheme.backdropSolidPresets, id: \.self) { color in
                    let isSelected = viewModel.backdrop.solidColor == color
                    Button {
                        viewModel.updateBackdrop {
                            $0.isEnabled = true
                            $0.mode = .solid
                            $0.solidColor = color
                        }
                    } label: {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(color.swiftUIColor)
                            .frame(height: 26)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(
                                        isSelected ? Color.accentColor : Color.primary.opacity(0.16),
                                        lineWidth: isSelected ? 2 : 1
                                    )
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack {
                Text(L10n.tr("backdrop.custom_color"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(viewModel.backdrop.solidColor.hexString)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                ColorPicker(
                    "",
                    selection: Binding(
                        get: { viewModel.backdrop.solidColor.swiftUIColor },
                        set: { newColor in
                            viewModel.updateBackdrop {
                                $0.isEnabled = true
                                $0.mode = .solid
                                $0.solidColor = BSColor.from(swiftUIColor: newColor)
                            }
                        }
                    ),
                    supportsOpacity: false
                )
                .labelsHidden()
            }
        }
    }

    private var colormixModeControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
                ForEach(BSTheme.backdropGradientPresets) { preset in
                    let isSelected = viewModel.backdrop.gradientFrom == preset.from
                        && viewModel.backdrop.gradientTo == preset.to
                    Button {
                        viewModel.updateBackdrop {
                            $0.isEnabled = true
                            $0.mode = .colormix
                            $0.gradientFrom = preset.from
                            $0.gradientTo = preset.to
                            $0.gradientType = preset.type
                            $0.gradientSeed = preset.seed
                        }
                    } label: {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [preset.from.swiftUIColor, preset.to.swiftUIColor],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(height: 28)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(
                                        isSelected ? Color.white : Color.primary.opacity(0.15),
                                        lineWidth: isSelected ? 2 : 1
                                    )
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(localizedGradientPresetName(preset))
                }
            }

            HStack {
                Text(L10n.tr("backdrop.style"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Picker(
                    L10n.tr("backdrop.gradient_style"),
                    selection: Binding(
                        get: { viewModel.backdrop.gradientType },
                        set: { type in
                            viewModel.updateBackdrop {
                                $0.isEnabled = true
                                $0.gradientType = type
                            }
                        }
                    )
                ) {
                    ForEach(BackdropGradientType.allCases, id: \.self) { type in
                        Text(type.displayName).tag(type)
                    }
                }
                .labelsHidden()
                .frame(width: 150)
                .controlSize(.small)
                .id(localization.revision)
            }

            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    Text(L10n.tr("backdrop.from"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                    ColorPicker(
                        "",
                        selection: Binding(
                            get: { viewModel.backdrop.gradientFrom.swiftUIColor },
                            set: { newColor in
                                viewModel.updateBackdrop {
                                    $0.isEnabled = true
                                    $0.gradientFrom = BSColor.from(swiftUIColor: newColor)
                                }
                            }
                        ),
                        supportsOpacity: false
                    )
                    .labelsHidden()
                }

                Button {
                    viewModel.reverseBackdropGradient()
                } label: {
                    Image(systemName: "arrow.left.arrow.right")
                        .font(.system(size: 11))
                }
                .buttonStyle(BSToolbarIconButtonStyle(compact: true))
                .help(L10n.tr("backdrop.reverse_gradient_help"))

                HStack(spacing: 4) {
                    Text(L10n.tr("backdrop.to"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                    ColorPicker(
                        "",
                        selection: Binding(
                            get: { viewModel.backdrop.gradientTo.swiftUIColor },
                            set: { newColor in
                                viewModel.updateBackdrop {
                                    $0.isEnabled = true
                                    $0.gradientTo = BSColor.from(swiftUIColor: newColor)
                                }
                            }
                        ),
                        supportsOpacity: false
                    )
                    .labelsHidden()
                }

                Spacer()

                Button {
                    viewModel.randomizeBackdropGradient()
                } label: {
                    Image(systemName: "shuffle")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(BSToolbarIconButtonStyle(compact: true))
                .help(L10n.tr("backdrop.randomize_gradient_help"))
            }
        }
    }

    private var imageModeControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                ForEach(BSTheme.wallpaperPresets) { preset in
                    let isSelected = viewModel.backdrop.wallpaperPresetID == preset.id
                    Button {
                        viewModel.updateBackdrop {
                            $0.isEnabled = true
                            $0.mode = .image
                            $0.wallpaperPresetID = preset.id
                            $0.customImageURL = nil
                        }
                    } label: {
                        ZStack(alignment: .bottomLeading) {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(
                                    LinearGradient(
                                        colors: preset.colors.map(\.swiftUIColor),
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                )
                            Text(localizedWallpaperPresetName(preset))
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.white)
                                .shadow(radius: 2)
                                .padding(4)
                        }
                        .frame(height: 44)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(
                                    isSelected ? Color.accentColor : Color.primary.opacity(0.15),
                                    lineWidth: isSelected ? 2 : 1
                                )
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack(spacing: 8) {
                Button {
                    viewModel.chooseCustomBackdropImage()
                } label: {
                    Label(L10n.tr("backdrop.choose_image"), systemImage: "photo.badge.plus")
                        .font(.system(size: 11))
                        .fixedSize(horizontal: true, vertical: false)
                }
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)

                if let customURL = viewModel.backdrop.customImageURL {
                    Text(customURL.lastPathComponent)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            sliderRow(
                title: L10n.tr("backdrop.image_blur"),
                value: Binding(
                    get: { viewModel.backdrop.imageBlur },
                    set: { val in
                        viewModel.updateBackdrop {
                            $0.isEnabled = true
                            $0.imageBlur = val.rounded()
                        }
                    }
                ),
                range: 0...7,
                step: 1
            )
        }
    }

    // MARK: - Window Mockup Frame

    private enum FramePickerOption: Int, CaseIterable {
        case none = 0
        case macOS = 1
        case browser = 2
    }

    private var selectedFrameOption: FramePickerOption {
        switch viewModel.backdrop.frameStyle {
        case .none: return .none
        case .macOSWindow: return .macOS
        case .browserWindow: return .browser
        }
    }

    private var mockupFrameSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.tr("backdrop.frame.title"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)

            Picker(
                L10n.tr("backdrop.frame.title"),
                selection: Binding(
                    get: { selectedFrameOption },
                    set: { option in
                        switch option {
                        case .none:
                            viewModel.setBackdropFrameStyle(.none)
                        case .macOS:
                            viewModel.setBackdropFrameStyle(.macOSWindow(title: L10n.tr("app.name"), isDark: false))
                        case .browser:
                            viewModel.setBackdropFrameStyle(.browserWindow(urlText: "https://example.com", isDark: false))
                        }
                    }
                )
            ) {
                Text(L10n.tr("backdrop.frame.none")).tag(FramePickerOption.none)
                Text(L10n.tr("backdrop.frame.macos")).tag(FramePickerOption.macOS)
                Text(L10n.tr("backdrop.frame.browser")).tag(FramePickerOption.browser)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)

            switch viewModel.backdrop.frameStyle {
            case .none:
                EmptyView()
            case let .macOSWindow(title, isDark):
                HStack(spacing: 6) {
                    TextField(
                        L10n.tr("backdrop.frame.window_title_placeholder"),
                        text: Binding(
                            get: { title },
                            set: { viewModel.setBackdropFrameStyle(.macOSWindow(title: $0, isDark: isDark)) }
                        )
                    )
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    Toggle(
                        L10n.tr("backdrop.frame.dark"),
                        isOn: Binding(
                            get: { isDark },
                            set: { viewModel.setBackdropFrameStyle(.macOSWindow(title: title, isDark: $0)) }
                        )
                    )
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .fixedSize()
                }
            case let .browserWindow(urlText, isDark):
                HStack(spacing: 6) {
                    TextField(
                        "https://example.com",
                        text: Binding(
                            get: { urlText },
                            set: { viewModel.setBackdropFrameStyle(.browserWindow(urlText: $0, isDark: isDark)) }
                        )
                    )
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    Toggle(
                        L10n.tr("backdrop.frame.dark"),
                        isOn: Binding(
                            get: { isDark },
                            set: { viewModel.setBackdropFrameStyle(.browserWindow(urlText: urlText, isDark: $0)) }
                        )
                    )
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .fixedSize()
                }
            }
        }
    }

    // MARK: - 5 Backdrop Geometry Sliders (0...20)

    private var geometrySlidersSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.tr("backdrop.geometry"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)

            sliderRow(
                title: L10n.tr("backdrop.padding"),
                value: Binding(
                    get: { viewModel.backdrop.padding },
                    set: { v in viewModel.updateBackdrop { $0.isEnabled = true; $0.padding = v } }
                ),
                range: 0...20,
                step: 1
            )
            sliderRow(
                title: L10n.tr("backdrop.shadow"),
                value: Binding(
                    get: { viewModel.backdrop.shadow },
                    set: { v in viewModel.updateBackdrop { $0.isEnabled = true; $0.shadow = v } }
                ),
                range: 0...20,
                step: 1
            )
            sliderRow(
                title: L10n.tr("backdrop.inset"),
                value: Binding(
                    get: { viewModel.backdrop.inset },
                    set: { v in viewModel.updateBackdrop { $0.isEnabled = true; $0.inset = v } }
                ),
                range: 0...20,
                step: 1
            )
            sliderRow(
                title: L10n.tr("backdrop.outer_radius"),
                value: Binding(
                    get: { viewModel.backdrop.outerRadius },
                    set: { v in viewModel.updateBackdrop { $0.isEnabled = true; $0.outerRadius = v } }
                ),
                range: 0...20,
                step: 1
            )
            sliderRow(
                title: L10n.tr("backdrop.inner_radius"),
                value: Binding(
                    get: { viewModel.backdrop.innerRadius },
                    set: { v in viewModel.updateBackdrop { $0.isEnabled = true; $0.innerRadius = v } }
                ),
                range: 0...20,
                step: 1
            )
        }
    }

    private func sliderRow(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double
    ) -> some View {
        VStack(spacing: 2) {
            HStack {
                Text(title)
                    .font(.system(size: 11))
                Spacer()
                Text("\(Int(value.wrappedValue.rounded()))")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range, step: step)
                .controlSize(.mini)
        }
    }

    // MARK: - 10 Aspect Ratios + Auto-Crop

    private var aspectRatioSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L10n.tr("backdrop.aspect_ratio"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    viewModel.applyAutoCropForBackdrop()
                } label: {
                    Label(L10n.tr("backdrop.auto_crop"), systemImage: "crop")
                        .font(.system(size: 10, weight: viewModel.backdrop.autoCrop ? .semibold : .medium))
                        .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(BSToolbarIconButtonStyle(isSelected: viewModel.backdrop.autoCrop, compact: true))
                .fixedSize(horizontal: true, vertical: false)
                .help(L10n.tr("backdrop.auto_crop_help"))
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 74), spacing: 5)], spacing: 5) {
                ForEach(BackdropAspectRatio.allCases, id: \.self) { ratio in
                    let isSelected = viewModel.backdrop.aspectRatio == ratio
                    Button {
                        viewModel.updateBackdrop {
                            $0.isEnabled = true
                            $0.aspectRatio = ratio
                        }
                    } label: {
                        Text(ratio.displayName)
                            .font(.system(size: 10, weight: isSelected ? .semibold : .regular))
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(BSToolbarIconButtonStyle(isSelected: isSelected, compact: true))
                }
            }
        }
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: 6) {
            Button(L10n.tr("common.remove"), role: .destructive) {
                viewModel.removeBackdrop()
            }
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)

            Button(L10n.tr("common.reset")) {
                viewModel.resetBackdropToDefaults()
            }
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)

            Spacer()

            Button(L10n.tr("common.done")) {
                viewModel.setBackdropInspectorVisible(false)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: - Localized Preset Names

    private func localizedGradientPresetName(_ preset: BSTheme.GradientPreset) -> String {
        switch preset.id {
        case "sunset-mesh": return L10n.tr("backdrop.preset.sunset")
        case "ocean-diagonal": return L10n.tr("backdrop.preset.ocean")
        case "aurora-mesh": return L10n.tr("backdrop.preset.aurora")
        case "peach-diagonal": return L10n.tr("backdrop.preset.peach")
        case "midnight-radial": return L10n.tr("backdrop.preset.midnight")
        case "lavender-vertical": return L10n.tr("backdrop.preset.lavender")
        case "mint-vertical": return L10n.tr("backdrop.preset.mint")
        case "gold-radial": return L10n.tr("backdrop.preset.amber")
        default: return preset.name
        }
    }

    private func localizedWallpaperPresetName(_ preset: BSTheme.WallpaperPreset) -> String {
        switch preset.id {
        case "aurora": return L10n.tr("backdrop.preset.aurora")
        case "sunset": return L10n.tr("backdrop.preset.sunset")
        case "ocean": return L10n.tr("backdrop.preset.ocean")
        case "sonoma": return L10n.tr("backdrop.preset.sonoma")
        case "sequoia": return L10n.tr("backdrop.preset.sequoia")
        case "lavender": return L10n.tr("backdrop.preset.lavender")
        case "amber": return L10n.tr("backdrop.preset.amber")
        case "monochrome": return L10n.tr("backdrop.preset.mono")
        default: return preset.name
        }
    }
}
