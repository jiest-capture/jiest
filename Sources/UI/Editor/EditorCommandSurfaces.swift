import AppKit
import SwiftUI

struct EditorCommandPalette: View {
    @ObservedObject var viewModel: EditorViewModel
    @ObservedObject private var localization = LocalizationManager.shared
    @State private var query = ""

    private var commands: [(title: String, symbol: String, keywords: String, run: () -> Void)] {
        [
            (L10n.tr("tool.callout"), "text.bubble", "callout 气泡 氣泡", { viewModel.selectTool(.callout) }),
            (L10n.tr("tool.keycap"), "command.square", "keycap 键帽 鍵帽", { viewModel.selectTool(.keycap) }),
            (L10n.tr("tool.watermark"), "seal", "watermark 水印 浮水印", { viewModel.selectTool(.watermark) }),
            (L10n.tr("tool.polyline"), "point.topleft.down.curvedto.point.bottomright.up", "polyline 折线 折線", { viewModel.selectTool(.polyline) }),
            (L10n.tr("editor.toolbar.subject_lift_help"), "scissors", "抠图 摳圖 去背 subject", { viewModel.liftSubjectForPreview() }),
            (L10n.tr("editor.toolbar.auto_redact_help"), "eye.slash", "脱敏 遮蔽 redact", { viewModel.performAutoRedaction() }),
            (L10n.tr("editor.toolbar.ocr_help"), "text.viewfinder", "ocr 翻译 翻譯", { viewModel.runOCR() }),
            (L10n.tr("editor.toolbar.backdrop_help"), "rectangle.inset.filled", "背景 backdrop", { viewModel.toggleBackdropInspector() }),
            (L10n.tr("editor.toolbar.layers"), "square.3.layers.3d", "图层 圖層 layer", { viewModel.isLayerPanelVisible.toggle() }),
            (L10n.tr("main_menu.file.copy_base64"), "chevron.left.forwardslash.chevron.right", "base64 webp", { viewModel.copyBase64() })
        ]
    }

    private var filtered: [(title: String, symbol: String, keywords: String, run: () -> Void)] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return commands }
        return commands.filter {
            $0.title.lowercased().contains(q) || $0.keywords.lowercased().contains(q)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "command")
                TextField(L10n.tr("editor.command.placeholder"), text: $query)
                    .textFieldStyle(.plain)
                Button {
                    viewModel.isCommandPalettePresented = false
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
            }
            ForEach(Array(filtered.enumerated()), id: \.offset) { _, command in
                Button {
                    command.run()
                    viewModel.isCommandPalettePresented = false
                } label: {
                    Label(command.title, systemImage: command.symbol)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
            }
            if filtered.isEmpty {
                Text(L10n.tr("editor.command.empty"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(width: 360)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: BSTheme.cornerRadiusLarge, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: BSTheme.cornerRadiusLarge, style: .continuous)
                .strokeBorder(Color.primary.opacity(BSTheme.toolbarGroupBorderOpacity), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.18), radius: BSTheme.hudShadowRadius, y: 6)
        .environment(\.locale, localization.resolvedLanguage.locale)
    }
}

struct EditorShortcutSheet: View {
    @ObservedObject var viewModel: EditorViewModel
    @ObservedObject private var localization = LocalizationManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L10n.tr("editor.shortcuts.title"))
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Button(L10n.tr("common.close")) { viewModel.isShortcutSheetPresented = false }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            shortcut("⌘K", L10n.tr("editor.toolbar.commands"))
            shortcut("⌘W", L10n.tr("editor.close.shortcut"))
            shortcut("?", L10n.tr("editor.shortcuts.title"))
            shortcut("⌥⌘C / ⌥⌘V", L10n.tr("editor.shortcuts.style"))
            shortcut("A L R O T D H B S C M", L10n.tr("editor.shortcuts.tools"))
            shortcut("K W P", L10n.tr("editor.shortcuts.tutorial_tools"))
            Text(L10n.tr("editor.shortcuts.double_click"))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(width: 420)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: BSTheme.cornerRadiusLarge, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: BSTheme.cornerRadiusLarge, style: .continuous)
                .strokeBorder(Color.primary.opacity(BSTheme.hairlineOpacity), lineWidth: 1)
        )
        .environment(\.locale, localization.resolvedLanguage.locale)
    }

    private func shortcut(_ keys: String, _ title: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(keys).font(.system(size: 11, weight: .medium, design: .monospaced))
        }
        .font(.system(size: 12))
    }
}

struct EditorLayerPanel: View {
    @ObservedObject var viewModel: EditorViewModel
    @ObservedObject private var localization = LocalizationManager.shared

    private var layers: [Annotation] {
        _ = viewModel.layerRevision
        return viewModel.session.document.annotations.sorted { $0.zIndex > $1.zIndex }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(L10n.tr("editor.layers.title"))
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
            }
            .padding(10)
            Divider()
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(Array(layers.enumerated()), id: \.element.id) { index, annotation in
                        HStack(spacing: 6) {
                            Image(systemName: annotation.style.strokeColor == .annotationRed ? "circle.fill" : "circle")
                                .font(.system(size: 8))
                                .foregroundStyle(Color(nsColor: annotation.style.strokeColor.nsColor))
                            Text(annotation.kind.layerTitle)
                                .font(.system(size: 11))
                                .lineLimit(1)
                            Spacer()
                            Button {
                                viewModel.session.toggleAnnotationHidden(id: annotation.id)
                                viewModel.syncFromSession()
                            } label: {
                                Image(systemName: annotation.isHidden ? "eye.slash" : "eye")
                            }
                            .buttonStyle(.plain)
                            Button {
                                viewModel.session.toggleAnnotationLocked(id: annotation.id)
                                viewModel.syncFromSession()
                            } label: {
                                Image(systemName: annotation.isLocked ? "lock.fill" : "lock.open")
                            }
                            .buttonStyle(.plain)
                            Button { viewModel.session.moveAnnotation(fromIndex: index, toIndex: max(0, index - 1)); viewModel.syncFromSession() } label: {
                                Image(systemName: "chevron.up")
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(viewModel.session.selectedAnnotationID == annotation.id ? Color.accentColor.opacity(0.16) : Color.clear)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            viewModel.session.selectedAnnotationID = annotation.id
                            viewModel.syncFromSession()
                        }
                    }
                }
            }
        }
        .frame(width: BSTheme.layerPanelWidth)
        .background(BSVisualEffectView(material: .sidebar, blendingMode: .withinWindow))
        .environment(\.locale, localization.resolvedLanguage.locale)
    }
}

private extension AnnotationKind {
    var layerTitle: String {
        switch self {
        case .callout: return L10n.tr("tool.callout")
        case .keycap: return L10n.tr("tool.keycap")
        case .watermark: return L10n.tr("tool.watermark")
        case .polyline: return L10n.tr("tool.polyline")
        case .arrow: return L10n.tr("tool.arrow")
        case .rectangle: return L10n.tr("tool.rectangle")
        case .text: return L10n.tr("tool.text")
        case .conceal: return L10n.tr("tool.conceal")
        default: return L10n.tr("editor.layers.object")
        }
    }
}
