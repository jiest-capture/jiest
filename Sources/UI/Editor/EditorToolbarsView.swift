import AppKit
import Foundation
import SwiftUI

// MARK: - Native AppKit Canvas Host

struct CanvasViewContainer: NSViewRepresentable {
    let canvasView: NSView

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        embed(canvasView, in: container)
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if canvasView.superview !== nsView {
            nsView.subviews.forEach { $0.removeFromSuperview() }
            embed(canvasView, in: nsView)
        }
    }

    private func embed(_ child: NSView, in parent: NSView) {
        child.translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(child)
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            child.topAnchor.constraint(equalTo: parent.topAnchor),
            child.bottomAnchor.constraint(equalTo: parent.bottomAnchor)
        ])
    }
}

// MARK: - Editor Root View

struct EditorRootView: View {
    @ObservedObject var viewModel: EditorViewModel
    @ObservedObject private var localization = LocalizationManager.shared
    let canvasView: NSView

    var body: some View {
        VStack(spacing: 0) {
            EditorTopToolbarView(viewModel: viewModel)
            Divider().opacity(0.6)

            if viewModel.shouldShowSubToolbar {
                EditorSubToolbarView(viewModel: viewModel)
                    .transition(.move(edge: .top).combined(with: .opacity))
                Divider().opacity(0.6)
            }

            HStack(spacing: 0) {
                ZStack(alignment: .top) {
                    CanvasViewContainer(canvasView: canvasView)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if viewModel.activeSelectionRect != nil {
                        SelectionFloatingActionBar(viewModel: viewModel)
                            .padding(.top, 10)
                            .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    }

                    if let lifted = viewModel.liftedSubjectImage {
                        VStack {
                            Spacer()
                            SubjectLiftPreviewBar(image: lifted, viewModel: viewModel)
                                .padding(.bottom, 14)
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    } else if viewModel.isLiftingSubject {
                        VStack {
                            Spacer()
                            HStack(spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                Text(L10n.tr("editor.subject_lift.extracting"))
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(.regularMaterial, in: Capsule())
                            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.16), lineWidth: 1))
                            .shadow(color: Color.black.opacity(0.18), radius: 8, y: 4)
                            .padding(.bottom, 14)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                }

                if viewModel.isLayerPanelVisible {
                    Divider().opacity(0.6)
                    EditorLayerPanel(viewModel: viewModel)
                        .transition(.move(edge: .trailing))
                }

                if viewModel.isBackdropInspectorVisible {
                    Divider().opacity(0.6)
                    BackdropInspectorView(viewModel: viewModel)
                        .transition(.move(edge: .trailing))
                }
            }
            .overlay(alignment: .top) {
                if viewModel.isCommandPalettePresented {
                    EditorCommandPalette(viewModel: viewModel)
                        .padding(.top, 8)
                }
            }
            .overlay(alignment: .center) {
                if viewModel.isShortcutSheetPresented {
                    EditorShortcutSheet(viewModel: viewModel)
                }
            }

            Divider().opacity(0.6)
            EditorStatusBarView(viewModel: viewModel)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .environment(\.locale, localization.resolvedLanguage.locale)
        .animation(.easeInOut(duration: 0.16), value: viewModel.shouldShowSubToolbar)
        .animation(.easeInOut(duration: 0.18), value: viewModel.isBackdropInspectorVisible)
        .animation(.easeInOut(duration: 0.14), value: viewModel.activeSelectionRect != nil)
        .animation(.easeInOut(duration: 0.18), value: viewModel.liftedSubjectImage != nil)
        .animation(.easeInOut(duration: 0.18), value: viewModel.isLiftingSubject)
    }
}

private struct SubjectLiftPreviewBar: View {
    let image: CGImage
    @ObservedObject var viewModel: EditorViewModel

    var body: some View {
        HStack(spacing: 10) {
            Image(decorative: image, scale: 2.0)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 44, height: 34)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(0.08))
                )
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

            VStack(alignment: .leading, spacing: 1) {
                Text(L10n.tr("editor.subject_lift.extracted_title"))
                    .font(.system(size: 11.5, weight: .semibold))
                Text("\(image.width) × \(image.height) px")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            Divider().frame(height: 22)

            Button {
                viewModel.copyLiftedSubject()
            } label: {
                Label(L10n.tr("editor.subject_lift.copy_png"), systemImage: "doc.on.clipboard")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)

            Button {
                viewModel.pinLiftedSubject()
            } label: {
                Label(L10n.tr("editor.subject_lift.pin"), systemImage: "pin")
                    .font(.system(size: 11))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button {
                viewModel.applyLiftedSubjectToCanvas()
            } label: {
                Label(L10n.tr("editor.subject_lift.insert_to_canvas"), systemImage: "plus.square.on.square")
                    .font(.system(size: 11))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button {
                viewModel.dismissLiftedSubject()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .padding(.leading, 2)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.16), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.22), radius: 12, y: 5)
    }
}

// MARK: - Top Instrument Toolbar (`toolbarMain`, SPEC §4.1)

struct EditorTopToolbarView: View {
    @ObservedObject var viewModel: EditorViewModel
    @ObservedObject private var localization = LocalizationManager.shared
    @State private var shareAnchorView: NSView?

    private static let drawingTools: [ToolType] = [
        .select,
        .arrow,
        .line,
        .rectangle,
        .oval,
        .text,
        .freehand,
        .highlighter,
        .conceal,
        .spotlight,
        .counter,
        .magnifier
    ]

    var body: some View {
        HStack(spacing: 4) {
            // Session History & Undo/Redo
            HStack(spacing: 1) {
                toolbarButton(systemImage: "chevron.left", tooltip: L10n.tr("editor.toolbar.previous_capture")) {
                    viewModel.restorePreviousPic()
                }
                .disabled(!viewModel.canRestorePrevious)

                toolbarButton(systemImage: "chevron.right", tooltip: L10n.tr("editor.toolbar.next_capture")) {
                    viewModel.goToNextPic()
                }
                .disabled(!viewModel.canGoToNext)

                Divider().frame(height: 18).padding(.horizontal, 2)

                toolbarButton(systemImage: "arrow.uturn.backward", tooltip: L10n.tr("editor.toolbar.undo")) {
                    viewModel.undo()
                }
                .disabled(!viewModel.canUndo)

                toolbarButton(systemImage: "arrow.uturn.forward", tooltip: L10n.tr("editor.toolbar.redo")) {
                    viewModel.redo()
                }
                .disabled(!viewModel.canRedo)
            }
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)

            Divider().frame(height: 20).padding(.horizontal, 1)

            // Scrollable Instruments Strip
            ScrollView(.horizontal, showsIndicators: true) {
                HStack(spacing: 4) {
                    instrumentButton(for: .select)
                    toolMenu(tools: [.rectangle, .oval, .line, .arrow, .polyline], fallbackSymbol: "square.on.square")
                    toolMenu(tools: [.text, .callout, .keycap], fallbackSymbol: "textformat")
                    toolMenu(tools: [.freehand, .highlighter], fallbackSymbol: "scribble")
                    concealBlurEraseButton
                    mosaicToolButton
                    toolMenu(tools: [.spotlight, .counter, .magnifier, .watermark], fallbackSymbol: "sparkles")

                    Divider().frame(height: 18).padding(.horizontal, 2)

                    Button {
                        viewModel.toggleStructuredOCRPopover()
                    } label: {
                        Group {
                            if viewModel.isRunningStructuredOCR {
                                ProgressView()
                                    .controlSize(.mini)
                            } else {
                                Image(systemName: "text.viewfinder")
                                    .font(.system(size: 12, weight: .medium))
                            }
                        }
                        .frame(width: 18, height: 20)
                    }
                    .buttonStyle(BSToolbarIconButtonStyle(isSelected: viewModel.isStructuredOCRPopoverPresented, compact: true))
                    .help(L10n.tr("editor.toolbar.ocr_help"))
                    .popover(isPresented: $viewModel.isStructuredOCRPopoverPresented, arrowEdge: .bottom) {
                        StructuredOCRPopoverView(viewModel: viewModel)
                    }

                    Button {
                        viewModel.toggleAutoRedactPopover()
                    } label: {
                        Group {
                            if viewModel.isScanningRedaction {
                                ProgressView()
                                    .controlSize(.mini)
                            } else {
                                Image(systemName: "eye.slash.circle")
                                    .font(.system(size: 12, weight: .medium))
                            }
                        }
                        .frame(width: 18, height: 20)
                    }
                    .buttonStyle(BSToolbarIconButtonStyle(isSelected: viewModel.isAutoRedactPopoverPresented, compact: true))
                    .help(L10n.tr("editor.toolbar.auto_redact_help"))
                    .popover(isPresented: $viewModel.isAutoRedactPopoverPresented, arrowEdge: .bottom) {
                        AutoRedactionPopoverView(viewModel: viewModel)
                    }

                    toolbarButton(
                        systemImage: "rectangle.inset.filled",
                        isSelected: viewModel.isBackdropInspectorVisible || viewModel.backdrop.isEnabled,
                        tooltip: L10n.tr("editor.toolbar.backdrop_help")
                    ) {
                        viewModel.toggleBackdropInspector()
                    }

                    // Overflow menu for secondary tools so the bar fits cleanly on compact (820pt) windows
                    Menu {
                        Button {
                            viewModel.liftSubjectForPreview()
                        } label: {
                            Label(
                                L10n.tr(viewModel.isLiftingSubject ? "editor.subject_lift.extracting" : "editor.toolbar.subject_lift_help"),
                                systemImage: "scissors"
                            )
                        }
                        .disabled(viewModel.isLiftingSubject)

                        Button {
                            viewModel.addCapture()
                        } label: {
                            Label(L10n.tr("editor.toolbar.add_capture_help"), systemImage: "photo.badge.plus")
                        }

                        Button {
                            viewModel.openCurrentDocumentInNewWindow()
                        } label: {
                            Label(L10n.tr("editor.toolbar.open_in_new_window"), systemImage: "macwindow.badge.plus")
                        }

                        Divider()

                        Button {
                            viewModel.runOCR()
                        } label: {
                            Label(L10n.tr("editor.toolbar.quick_plain_ocr"), systemImage: "text.viewfinder")
                        }

                        Button {
                            viewModel.copyBase64()
                        } label: {
                            Label(L10n.tr("main_menu.file.copy_base64"), systemImage: "chevron.left.forwardslash.chevron.right")
                        }

                        Button {
                            viewModel.printCurrentImage()
                        } label: {
                            Label(L10n.tr("main_menu.file.print"), systemImage: "printer")
                        }
                    } label: {
                        Group {
                            if viewModel.isLiftingSubject {
                                ProgressView()
                                    .controlSize(.mini)
                            } else {
                                Image(systemName: "ellipsis.circle")
                                    .font(.system(size: 12, weight: .medium))
                            }
                        }
                        .frame(width: 18, height: 20)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help(L10n.tr("editor.toolbar.more_tools_help"))

                    toolbarButton(systemImage: "square.3.layers.3d", isSelected: viewModel.isLayerPanelVisible, tooltip: L10n.tr("editor.toolbar.layers")) {
                        viewModel.isLayerPanelVisible.toggle()
                    }
                    toolbarButton(systemImage: "command", tooltip: L10n.tr("editor.toolbar.commands")) {
                        viewModel.isCommandPalettePresented = true
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Divider().frame(height: 20).padding(.horizontal, 1)

            // Export & Window Chrome Actions
            exportGroup
                .layoutPriority(1)
        }
        .padding(.leading, BSTheme.titlebarTrafficLightSafeWidth)
        .padding(.trailing, 8)
        .frame(height: BSTheme.toolbarHeight)
        .background(BSVisualEffectView(material: .headerView, blendingMode: .withinWindow))
        .environment(\.locale, localization.resolvedLanguage.locale)
    }

    private func toolMenu(tools: [ToolType], fallbackSymbol: String) -> some View {
        let selected = tools.first { viewModel.activeTool == $0 }
        let symbol = selected?.systemImageName ?? fallbackSymbol
        return Menu {
            ForEach(tools, id: \.self) { tool in
                Button {
                    viewModel.selectTool(tool)
                } label: {
                    Label(tool.displayName, systemImage: tool.systemImageName)
                }
            }
            Divider()
            Button(L10n.tr("editor.toolbar.lock_tool")) {
                viewModel.lockTool(selected ?? tools[0])
            }
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 12.5, weight: selected == nil ? .regular : .semibold))
                .frame(width: 22, height: 20)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(tools.map(\.displayName).joined(separator: " / "))
    }

    private func instrumentButton(for tool: ToolType) -> some View {
        let isSelected = viewModel.activeTool == tool
        let keyHint = tool.shortcutKey.map { " (\(String($0).uppercased()))" } ?? ""
        return Button {
            viewModel.selectTool(tool)
        } label: {
            Image(systemName: tool.systemImageName)
                .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                .frame(width: 18, height: 20)
        }
        .buttonStyle(BSToolbarIconButtonStyle(isSelected: isSelected, compact: true))
        .help("\(tool.displayName)\(keyHint)")
    }

    private var concealBlurEraseButton: some View {
        let isSelected = viewModel.isBlurEraseToolSelected
        return Button {
            viewModel.selectBlurEraseTool()
        } label: {
            Image(systemName: ToolType.conceal.systemImageName)
                .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                .frame(width: 18, height: 20)
        }
        .buttonStyle(BSToolbarIconButtonStyle(isSelected: isSelected, compact: true))
        .help(L10n.tr("editor.toolbar.blur_erase_help"))
    }

    private var mosaicToolButton: some View {
        let isSelected = viewModel.isMosaicToolSelected
        return Button {
            viewModel.selectMosaicTool()
        } label: {
            Image(systemName: "square.grid.3x3.fill")
                .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                .frame(width: 18, height: 20)
        }
        .buttonStyle(BSToolbarIconButtonStyle(isSelected: isSelected, compact: true))
        .help(L10n.tr("editor.toolbar.mosaic_help"))
    }

    private func toolbarButton(
        systemImage: String,
        isSelected: Bool = false,
        isProminent: Bool = false,
        tooltip: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 18, height: 20)
        }
        .buttonStyle(BSToolbarIconButtonStyle(isSelected: isSelected, isProminent: isProminent, compact: true))
        .help(tooltip)
    }

    // MARK: - Export & Drag-Out Group (`scExportButtons` + `btnDragOut`)

    private var exportGroup: some View {
        HStack(spacing: 1) {
            toolbarButton(
                systemImage: viewModel.alwaysOnTop ? "pin.square.fill" : "pin.square",
                isSelected: viewModel.alwaysOnTop,
                tooltip: L10n.tr("editor.toolbar.always_on_top_help")
            ) {
                viewModel.toggleAlwaysOnTop()
            }

            toolbarButton(systemImage: "pin", tooltip: L10n.tr("editor.toolbar.pin_help")) {
                viewModel.pinCurrentImage()
            }

            toolbarButton(systemImage: "doc.on.clipboard", tooltip: L10n.tr("main_menu.file.copy_image") + " (⇧⌘C)") {
                viewModel.copyImage()
            }

            // Export & Save Popover (mutually exclusive with Backdrop/Resize/OCR/AutoRedact)
            Button {
                viewModel.toggleExportPopover()
            } label: {
                Image(systemName: "square.and.arrow.down")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 18, height: 20)
            }
            .buttonStyle(BSToolbarIconButtonStyle(isSelected: viewModel.isExportPopoverPresented, compact: true))
            .help(L10n.tr("editor.toolbar.save_help"))
            .popover(isPresented: $viewModel.isExportPopoverPresented, arrowEdge: .bottom) {
                ExportPopoverView(viewModel: viewModel)
            }

            ZStack {
                ShareAnchorBridge { view in
                    shareAnchorView = view
                }
                .frame(width: 24, height: 24)
                toolbarButton(systemImage: "square.and.arrow.up", tooltip: L10n.tr("editor.toolbar.share_help")) {
                    viewModel.shareCurrentImage(relativeTo: shareAnchorView)
                }
            }

            toolbarButton(systemImage: "icloud.and.arrow.up", tooltip: L10n.tr("editor.toolbar.upload_help")) {
                viewModel.uploadImage()
            }

            // Drag-Out File Handle (`btnDragOut`)
            ZStack {
                RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall, style: .continuous)
                    .fill(Color.primary.opacity(0.07))
                    .overlay(
                        RoundedRectangle(cornerRadius: BSTheme.cornerRadiusSmall, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
                    )
                Image(systemName: "hand.draw")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)

                DragOutOverlayRepresentable(
                    tooltip: L10n.tr("editor.toolbar.drag_out_help"),
                    providerFactory: { viewModel.makeDragOutPayload() }
                )
            }
            .frame(width: 26, height: 24)

            // Icon + Text Action: 【保存】 to a user-selected folder
            Button {
                viewModel.promptAndSaveToFolder()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 12, weight: .semibold))
                    Text(L10n.tr("editor.toolbar.save_to_folder"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, 3)
                .frame(height: 20)
            }
            .buttonStyle(BSToolbarIconButtonStyle(compact: true))
            .padding(.leading, 4)
            .fixedSize(horizontal: true, vertical: false)
            .help(L10n.tr("editor.toolbar.save_to_folder_help"))

            // Rightmost Icon + Text Primary Action: 【完成并复制剪切板】
            Button {
                viewModel.finishAndCopyToClipboard()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                    Text(L10n.tr("editor.toolbar.finish_and_copy"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, 3)
                .frame(height: 20)
            }
            .buttonStyle(BSToolbarIconButtonStyle(isProminent: true, compact: true))
            .fixedSize(horizontal: true, vertical: false)
            .help(L10n.tr("editor.toolbar.finish_and_copy_help"))
            .popover(isPresented: $viewModel.isUnredactedCopyPopoverPresented, arrowEdge: .bottom) {
                UnredactedCopyConfirmPopoverView(viewModel: viewModel)
            }
            .padding(.leading, 4)
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}

private struct ShareAnchorBridge: NSViewRepresentable {
    let onResolve: @MainActor (NSView) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            onResolve(view)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

// MARK: - Selection Contextual Action Pill (`scSelectionButtons`)

struct SelectionFloatingActionBar: View {
    @ObservedObject var viewModel: EditorViewModel
    @ObservedObject private var localization = LocalizationManager.shared

    var body: some View {
        HStack(spacing: 4) {
            Button {
                viewModel.cropToSelection()
            } label: {
                Label(L10n.tr("editor.selection.crop"), systemImage: "crop")
                    .font(.system(size: 11, weight: .semibold))
                    .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)
            .help(L10n.tr("editor.selection.crop_help"))

            Button {
                viewModel.runOCR()
            } label: {
                Label(L10n.tr("editor.selection.ocr"), systemImage: "text.viewfinder")
                    .font(.system(size: 11))
                    .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)
            .help(L10n.tr("editor.toolbar.ocr_help"))

            Button {
                viewModel.imprintSelectionSize()
            } label: {
                Label(L10n.tr("editor.selection.size"), systemImage: "ruler")
                    .font(.system(size: 11))
                    .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)
            .help(L10n.tr("editor.selection.size_help"))

            Button {
                viewModel.quickConcealSelection()
            } label: {
                Label(L10n.tr("editor.selection.conceal"), systemImage: "drop.halffull")
                    .font(.system(size: 11))
                    .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize(horizontal: true, vertical: false)
            .help(L10n.tr("editor.selection.conceal_help"))

            Button {
                viewModel.resetSelection()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(L10n.tr("editor.selection.clear_help"))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.14), lineWidth: 1))
        .shadow(color: Color.black.opacity(0.16), radius: 8, y: 3)
        .environment(\.locale, localization.resolvedLanguage.locale)
    }
}

// MARK: - Contextual Sub-Toolbar (`svToolbar`, SPEC §4.1 & §5)

struct EditorSubToolbarView: View {
    @ObservedObject var viewModel: EditorViewModel
    @ObservedObject private var localization = LocalizationManager.shared

    private static let fontSizePresets: [Int] = [12, 14, 18, 24, 32, 48, 64]
    private static let quickFontSizePresets: [Int] = [14, 18, 24, 32]
    private static let borderWidthPresets: [(label: String, width: CGFloat)] = [
        ("S", 2),
        ("M", 4),
        ("L", 8),
        ("XL", 14)
    ]
    private static let opacityPresets: [(label: String, value: CGFloat)] = [
        ("25%", 0.25),
        ("50%", 0.50),
        ("100%", 1.0)
    ]

    var body: some View {
        let contextTool = viewModel.subToolbarContextTool
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                // Back / Exit Tool button
                Button {
                    viewModel.exitSubToolbar()
                } label: {
                    Image(systemName: "chevron.backward")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 18, height: 20)
                }
                .buttonStyle(BSToolbarIconButtonStyle(compact: true))
                .help(L10n.tr("editor.sub.back_to_select_help"))

                Text(viewModel.subToolbarTitle)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)

                Divider().frame(height: 16)

                if toolUsesColor(contextTool) {
                    colorSwatchesControl
                    Divider().frame(height: 16)
                }

                if toolUsesLegacySizeSlider(contextTool) {
                    sizeSliderControl(label: sizeSliderLabel(for: contextTool))
                    Divider().frame(height: 16)
                }

                toolSpecificControls(for: contextTool)

                if viewModel.selectedAnnotation != nil {
                    Divider().frame(height: 16)
                    layerOrderControls
                    alignDistributeMenu
                    Divider().frame(height: 16)
                    Button(role: .destructive) {
                        viewModel.session.deleteSelectedAnnotation()
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11.5))
                    }
                    .buttonStyle(BSToolbarIconButtonStyle(compact: true))
                    .help(L10n.tr("editor.sub.delete_annotation_help"))
                }
            }
            .padding(.horizontal, 10)
        }
        .frame(height: BSTheme.subToolbarHeight)
        .background(BSVisualEffectView(material: .titlebar, blendingMode: .withinWindow))
        .environment(\.locale, localization.resolvedLanguage.locale)
    }

    private func toolUsesColor(_ tool: ToolType) -> Bool {
        switch tool {
        case .conceal, .imageOverlay, .ruler:
            return false
        default:
            return true
        }
    }

    private func toolUsesLegacySizeSlider(_ tool: ToolType) -> Bool {
        switch tool {
        case .freehand, .highlighter, .spotlight, .counter, .magnifier:
            return true
        default:
            return false
        }
    }

    private func sizeSliderLabel(for tool: ToolType) -> String {
        switch tool {
        case .highlighter: return L10n.tr("editor.sub.width")
        case .spotlight: return L10n.tr("editor.sub.border")
        case .magnifier: return L10n.tr("editor.sub.zoom")
        case .counter: return L10n.tr("editor.sub.size")
        default: return L10n.tr("editor.sub.stroke")
        }
    }

    private var colorSwatchesControl: some View {
        HStack(spacing: 2) {
            ForEach(BSColor.defaultPalette, id: \.self) { swatch in
                colorSwatchButton(swatch)
            }

            if !viewModel.recentColors.isEmpty {
                Divider().frame(height: 14).padding(.horizontal, 2)
                HStack(spacing: 1) {
                    ForEach(viewModel.recentColors, id: \.self) { recent in
                        colorSwatchButton(recent)
                            .help(L10n.tr("editor.sub.recent_colors_help"))
                    }
                }
            }

            ColorPicker(
                "",
                selection: Binding(
                    get: { viewModel.style.strokeColor.withAlpha(1.0).swiftUIColor },
                    set: { color in
                        viewModel.setStrokeColor(BSColor.from(swiftUIColor: color))
                    }
                ),
                supportsOpacity: false
            )
            .labelsHidden()
            .frame(width: 30)
            .padding(.leading, 2)
            .help(L10n.tr("editor.sub.color_wheel_help"))
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func colorSwatchButton(_ swatch: BSColor) -> some View {
        let isSelected = viewModel.style.strokeColor.hexString.caseInsensitiveCompare(swatch.hexString) == .orderedSame
        return Button {
            viewModel.setStrokeColor(swatch)
        } label: {
            Circle()
                .fill(swatch.swiftUIColor)
                .frame(width: 14, height: 14)
                .overlay(
                    Circle()
                        .strokeBorder(
                            isSelected ? Color.accentColor : Color.primary.opacity(0.24),
                            lineWidth: isSelected ? 2 : 0.8
                        )
                )
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func sizeSliderControl(label: String) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: true, vertical: false)
            Slider(
                value: Binding(
                    get: { viewModel.style.sizeLevel },
                    set: { val in
                        let snapped = val.rounded()
                        viewModel.updateStyle {
                            $0.sizeLevel = snapped
                            $0.magnifierZoomFactor = 1.5 + (snapped / 7.0) * 2.5
                        }
                    }
                ),
                in: 0...7,
                step: 1
            )
            .frame(width: 76)
            .controlSize(.mini)
            Text("\(Int(viewModel.style.sizeLevel.rounded()))")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 14, alignment: .trailing)
                .fixedSize(horizontal: true, vertical: false)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func borderWidthSliderControl(label: String) -> some View {
        let resolved = viewModel.style.resolvedStrokeWidth
        let sliderValue = min(max(Double(resolved), 1.0), 24.0)
        return HStack(spacing: 4) {
            Text(label)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: true, vertical: false)
            Slider(
                value: Binding(
                    get: { sliderValue },
                    set: { val in
                        viewModel.setBorderWidth(CGFloat(val.rounded()))
                    }
                ),
                in: 1...24,
                step: 1
            )
            .frame(width: 60)
            .controlSize(.mini)
            Text("\(Int(resolved.rounded())) px")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(minWidth: 28, alignment: .trailing)
                .fixedSize(horizontal: true, vertical: false)
            HStack(spacing: 2) {
                ForEach(Self.borderWidthPresets, id: \.label) { preset in
                    let active = abs(resolved - preset.width) < 0.5
                    quickPresetChip(preset.label, isActive: active) {
                        viewModel.setBorderWidth(preset.width)
                    }
                }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .help(L10n.tr("editor.sub.border_width_help", label))
    }

    private var opacitySliderControl: some View {
        let percentage = Double((viewModel.style.opacity * 100.0).rounded())
        let sliderValue = min(max(percentage, 10.0), 100.0)
        return HStack(spacing: 4) {
            Text(L10n.tr("editor.sub.opacity"))
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: true, vertical: false)
            Slider(
                value: Binding(
                    get: { sliderValue },
                    set: { val in
                        let snapped = (val / 5.0).rounded() * 5.0
                        viewModel.setOpacity(CGFloat(snapped / 100.0))
                    }
                ),
                in: 10...100,
                step: 5
            )
            .frame(width: 58)
            .controlSize(.mini)
            Text("\(Int(percentage))%")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(minWidth: 28, alignment: .trailing)
                .fixedSize(horizontal: true, vertical: false)
            HStack(spacing: 2) {
                ForEach(Self.opacityPresets, id: \.label) { preset in
                    let active = abs(viewModel.style.opacity - preset.value) < 0.03
                    quickPresetChip(preset.label, isActive: active) {
                        viewModel.setOpacity(preset.value)
                    }
                }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .help(L10n.tr("editor.sub.opacity_help"))
    }

    private var fontSizeControl: some View {
        let resolved = viewModel.style.resolvedFontSize
        let sliderValue = min(max(Double(resolved), 10.0), 72.0)
        return HStack(spacing: 4) {
            Text(L10n.tr("editor.sub.font"))
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: true, vertical: false)
            Slider(
                value: Binding(
                    get: { sliderValue },
                    set: { val in
                        viewModel.setFontSize(CGFloat(val.rounded()))
                    }
                ),
                in: 10...72,
                step: 1
            )
            .frame(width: 64)
            .controlSize(.mini)

            Menu {
                ForEach(Self.fontSizePresets, id: \.self) { preset in
                    Button {
                        viewModel.setFontSize(CGFloat(preset))
                    } label: {
                        if Int(resolved.rounded()) == preset {
                            Label("\(preset) pt", systemImage: "checkmark")
                        } else {
                            Text("\(preset) pt")
                        }
                    }
                }
            } label: {
                Text("\(Int(resolved.rounded())) pt")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 34, alignment: .trailing)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .menuStyle(.borderlessButton)
            .fixedSize(horizontal: true, vertical: false)
            .help(L10n.tr("editor.sub.font_presets_help"))

            HStack(spacing: 2) {
                ForEach(Self.quickFontSizePresets, id: \.self) { preset in
                    let active = Int(resolved.rounded()) == preset
                    quickPresetChip("\(preset)", isActive: active) {
                        viewModel.setFontSize(CGFloat(preset))
                    }
                }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .help(L10n.tr("editor.sub.font_size_help"))
    }

    private func quickPresetChip(_ title: String, isActive: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 9.5, weight: isActive ? .semibold : .medium, design: .monospaced))
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(isActive ? Color.accentColor.opacity(0.22) : Color.primary.opacity(0.06))
                )
                .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                .contentShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
    }

    private var mosaicGranularityControl: some View {
        let granularity = viewModel.style.mosaicGranularity
        return HStack(spacing: 5) {
            Text(L10n.tr("editor.sub.granularity"))
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: true, vertical: false)
            Slider(
                value: Binding(
                    get: { Double(min(max(granularity, 4), 48)) },
                    set: { val in
                        let snapped = Int((val / 2.0).rounded()) * 2
                        viewModel.setMosaicGranularity(snapped)
                    }
                ),
                in: 4...48,
                step: 2
            )
            .frame(width: 84)
            .controlSize(.mini)
            Text("\(granularity) px")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(minWidth: 34, alignment: .trailing)
                .fixedSize(horizontal: true, vertical: false)
        }
        .fixedSize(horizontal: true, vertical: false)
        .help(L10n.tr("editor.sub.granularity_help"))
    }

    @ViewBuilder
    private func toolSpecificControls(for tool: ToolType) -> some View {
        switch tool {
        case .arrow:
            opacitySliderControl
            Divider().frame(height: 16)
            borderWidthSliderControl(label: L10n.tr("editor.sub.width"))
            Divider().frame(height: 16)

            Picker(
                L10n.tr("editor.sub.arrow_type"),
                selection: Binding(
                    get: { viewModel.style.arrowType },
                    set: { val in viewModel.updateStyle { $0.arrowType = val } }
                )
            ) {
                Text(L10n.tr("editor.sub.arrow.shape")).tag(ArrowType.shape)
                Text(L10n.tr("editor.sub.arrow.line")).tag(ArrowType.line)
                Text(L10n.tr("editor.sub.arrow.double")).tag(ArrowType.double)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)
            .fixedSize()
            .id(localization.revision)

            Toggle(
                L10n.tr("editor.sub.arrow.alt_head"),
                isOn: Binding(
                    get: { viewModel.style.arrowAlternateStyle },
                    set: { val in viewModel.updateStyle { $0.arrowAlternateStyle = val } }
                )
            )
            .toggleStyle(.checkbox)
            .font(.system(size: 11))
            .fixedSize(horizontal: true, vertical: false)

            Button {
                viewModel.reverseSelectedArrowDirection()
            } label: {
                Label(L10n.tr("editor.sub.arrow.swap_tip"), systemImage: "arrow.left.arrow.right")
                    .font(.system(size: 10.5, weight: .medium))
                    .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(BSToolbarIconButtonStyle(compact: true))
            .disabled(!viewModel.hasSelectedArrow)
            .opacity(viewModel.hasSelectedArrow ? 1.0 : 0.45)
            .fixedSize(horizontal: true, vertical: false)
            .help(L10n.tr("editor.sub.arrow.swap_tip_help"))

            handDrawnControls

        case .line:
            borderWidthSliderControl(label: L10n.tr("editor.sub.width"))
            Divider().frame(height: 16)
            opacitySliderControl
            Divider().frame(height: 16)

            Picker(
                L10n.tr("editor.sub.line_style"),
                selection: Binding(
                    get: { viewModel.style.lineStyle },
                    set: { val in viewModel.updateStyle { $0.lineStyle = val } }
                )
            ) {
                Text(L10n.tr("editor.sub.line.solid")).tag(LineStyle.solid)
                Text(L10n.tr("editor.sub.line.dashed")).tag(LineStyle.dashed)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)
            .fixedSize()
            .id(localization.revision)

        case .rectangle, .oval:
            borderWidthSliderControl(label: L10n.tr("editor.sub.border"))
            Divider().frame(height: 16)
            opacitySliderControl
            Divider().frame(height: 16)
            fillModePicker
            handDrawnControls

        case .text:
            fontSizeControl
            Divider().frame(height: 16)
            opacitySliderControl
            Divider().frame(height: 16)
            fillModePicker
            if viewModel.style.fillMode == .transparent {
                Toggle(
                    L10n.tr("editor.sub.text_outline"),
                    isOn: Binding(
                        get: { viewModel.style.hasTextOutline },
                        set: { viewModel.setTextOutline($0) }
                    )
                )
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
                .fixedSize(horizontal: true, vertical: false)
                .help(L10n.tr("editor.sub.text_outline_help"))
            }
            Picker(
                L10n.tr("editor.sub.alignment"),
                selection: Binding(
                    get: { viewModel.style.textAlignment },
                    set: { val in viewModel.updateStyle { $0.textAlignment = val } }
                )
            ) {
                Image(systemName: "text.alignleft").tag(TextAlignmentMode.left)
                Image(systemName: "text.aligncenter").tag(TextAlignmentMode.center)
                Image(systemName: "text.alignright").tag(TextAlignmentMode.right)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)
            .fixedSize()
            .id(localization.revision)

            handDrawnControls

        case .freehand:
            opacitySliderControl
            Divider().frame(height: 16)
            Picker(
                L10n.tr("editor.sub.correction"),
                selection: Binding(
                    get: { viewModel.style.shapeCorrection },
                    set: { val in viewModel.updateStyle { $0.shapeCorrection = val } }
                )
            ) {
                Text(L10n.tr("editor.sub.correction.free")).tag(FreehandShapeCorrection.none)
                Text(L10n.tr("editor.sub.correction.rect")).tag(FreehandShapeCorrection.rectangle)
                Text(L10n.tr("editor.sub.correction.oval")).tag(FreehandShapeCorrection.oval)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)
            .fixedSize()
            .id(localization.revision)

        case .highlighter:
            Text(L10n.tr("editor.sub.highlighter_hint"))
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: true, vertical: false)

        case .conceal:
            Picker(
                L10n.tr("editor.sub.conceal_mode"),
                selection: Binding(
                    get: { viewModel.style.concealMode },
                    set: { val in viewModel.updateStyle { $0.concealMode = val } }
                )
            ) {
                Text(L10n.tr("editor.sub.conceal.mosaic")).tag(ConcealMode.mosaic)
                Text(L10n.tr("editor.sub.conceal.blur")).tag(ConcealMode.blur)
                Text(L10n.tr("editor.sub.conceal.blur_text")).tag(ConcealMode.blurText)
                Text(L10n.tr("editor.sub.conceal.erase")).tag(ConcealMode.erase)
                Text(L10n.tr("editor.sub.conceal.erase_text")).tag(ConcealMode.eraseText)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)
            .fixedSize()
            .id(localization.revision)

            shapePicker(
                selection: Binding(
                    get: { viewModel.style.concealShape },
                    set: { val in viewModel.updateStyle { $0.concealShape = val } }
                )
            )

            if viewModel.style.concealMode == .mosaic {
                Divider().frame(height: 16)
                mosaicGranularityControl
            } else if viewModel.style.concealMode == .blur || viewModel.style.concealMode == .blurText {
                Divider().frame(height: 16)
                HStack(spacing: 5) {
                    Text(L10n.tr("editor.sub.intensity"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                    Slider(
                        value: Binding(
                            get: { Double(viewModel.style.concealIntensity) },
                            set: { viewModel.setConcealIntensity(Int($0.rounded())) }
                        ),
                        in: 1...9,
                        step: 1
                    )
                    .frame(width: 72)
                    .controlSize(.mini)
                    Text("\(viewModel.style.concealIntensity)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 14, alignment: .trailing)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .fixedSize(horizontal: true, vertical: false)
            }

        case .spotlight:
            shapePicker(
                selection: Binding(
                    get: { viewModel.style.spotlightShape },
                    set: { val in viewModel.updateStyle { $0.spotlightShape = val } }
                )
            )

            HStack(spacing: 5) {
                Text(L10n.tr("editor.sub.dimness"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
                Slider(
                    value: Binding(
                        get: { Double(viewModel.style.spotlightDimness) },
                        set: { viewModel.setSpotlightDimness(Int($0.rounded())) }
                    ),
                    in: 1...9,
                    step: 1
                )
                .frame(width: 72)
                .controlSize(.mini)
                Text("\(viewModel.style.spotlightDimness * 10)%")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(width: 30, alignment: .trailing)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .fixedSize(horizontal: true, vertical: false)

        case .counter:
            opacitySliderControl
            Divider().frame(height: 16)
            Picker(
                "",
                selection: Binding(
                    get: { viewModel.counterUseAlphabeticSequence },
                    set: { viewModel.setCounterUseAlphabeticSequence($0) }
                )
            ) {
                Text(L10n.tr("editor.sub.counter_seq_num")).tag(false)
                Text(L10n.tr("editor.sub.counter_seq_alpha")).tag(true)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)
            .frame(width: 72)
            Divider().frame(height: 16)
            HStack(spacing: 5) {
                Text(L10n.tr("editor.sub.label"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
                TextField(
                    "1",
                    text: Binding(
                        get: { viewModel.counterLabelInput },
                        set: { viewModel.overrideCounterLabel($0) }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(width: 44)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
            }
            .fixedSize(horizontal: true, vertical: false)

        case .magnifier:
            Text(String(format: "%.1f×", viewModel.style.magnifierZoomFactor))
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: true, vertical: false)

        case .ruler:
            Picker(
                L10n.tr("editor.sub.units"),
                selection: Binding(
                    get: { viewModel.measurementUnit },
                    set: { unit in
                        viewModel.setMeasurementUnit(unit)
                        viewModel.updateStyle { $0.rulerUnit = unit }
                    }
                )
            ) {
                Text(L10n.tr("common.pixels_unit_short")).tag(MeasurementUnit.pixels)
                Text(L10n.tr("common.points_unit_short")).tag(MeasurementUnit.points)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)
            .fixedSize()
            .id(localization.revision)

            if viewModel.hasSelectedRuler {
                Button {
                    viewModel.convertSelectedRulerToDoubleArrow()
                } label: {
                    Label(L10n.tr("editor.sub.convert_to_arrow"), systemImage: "arrow.left.and.right")
                        .font(.system(size: 11))
                        .fixedSize(horizontal: true, vertical: false)
                }
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
            }

        case .imageOverlay:
            if let overlay = viewModel.selectedOverlayInfo {
                Button {
                    viewModel.toggleSelectedOverlayTransparency()
                } label: {
                    Label(
                        overlay.isSemiTransparent ? L10n.tr("editor.sub.opaque_100") : L10n.tr("editor.sub.semi_transparent_50"),
                        systemImage: "circle.lefthalf.filled"
                    )
                    .font(.system(size: 11))
                    .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(BSToolbarIconButtonStyle(isSelected: overlay.isSemiTransparent, compact: true))
                .fixedSize(horizontal: true, vertical: false)

                Button {
                    viewModel.exportSelectedOverlayCompareGIF()
                } label: {
                    Label(L10n.tr("editor.sub.export_compare_gif"), systemImage: "film")
                        .font(.system(size: 11, weight: .medium))
                        .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
            }

        default:
            EmptyView()
        }
    }

    private var fillModePicker: some View {
        Picker(
            L10n.tr("editor.sub.fill"),
            selection: Binding(
                get: { viewModel.style.fillMode },
                set: { val in viewModel.updateStyle { $0.fillMode = val } }
            )
        ) {
            Text(L10n.tr("editor.sub.fill.outline")).tag(AnnotationFillMode.transparent)
            Text(L10n.tr("editor.sub.fill.translucent")).tag(AnnotationFillMode.translucent)
            Text(L10n.tr("editor.sub.fill.opaque")).tag(AnnotationFillMode.opaque)
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .controlSize(.small)
        .fixedSize()
        .id(localization.revision)
    }

    private func shapePicker(selection: Binding<AnnotationShape>) -> some View {
        Picker(L10n.tr("editor.sub.shape"), selection: selection) {
            Text(L10n.tr("editor.sub.correction.rect")).tag(AnnotationShape.rectangle)
            Text(L10n.tr("editor.sub.correction.oval")).tag(AnnotationShape.oval)
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .controlSize(.small)
        .fixedSize()
        .id(localization.revision)
    }

    private var handDrawnControls: some View {
        HStack(spacing: 4) {
            Toggle(
                L10n.tr("editor.sub.hand_drawn"),
                isOn: Binding(
                    get: { viewModel.style.isHandDrawn },
                    set: { val in viewModel.updateStyle { $0.isHandDrawn = val } }
                )
            )
            .toggleStyle(.checkbox)
            .font(.system(size: 11))
            .fixedSize(horizontal: true, vertical: false)

            if viewModel.style.isHandDrawn {
                Button {
                    viewModel.randomizeHandDrawn()
                } label: {
                    Image(systemName: "shuffle")
                        .font(.system(size: 11))
                }
                .buttonStyle(BSToolbarIconButtonStyle(compact: true))
                .help(L10n.tr("editor.sub.randomize_hand_drawn_help"))
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var layerOrderControls: some View {
        HStack(spacing: 1) {
            Button {
                viewModel.bringSelectedToFront()
            } label: {
                Image(systemName: "square.3.layers.3d.top.filled")
                    .font(.system(size: 11))
                    .frame(width: 18, height: 20)
            }
            .buttonStyle(BSToolbarIconButtonStyle(compact: true))
            .help(L10n.tr("editor.sub.layer.bring_to_front"))

            Button {
                viewModel.bringSelectedForward()
            } label: {
                Image(systemName: "square.2.layers.3d.top.filled")
                    .font(.system(size: 11))
                    .frame(width: 18, height: 20)
            }
            .buttonStyle(BSToolbarIconButtonStyle(compact: true))
            .help(L10n.tr("editor.sub.layer.bring_forward"))

            Button {
                viewModel.sendSelectedBackward()
            } label: {
                Image(systemName: "square.2.layers.3d.bottom.filled")
                    .font(.system(size: 11))
                    .frame(width: 18, height: 20)
            }
            .buttonStyle(BSToolbarIconButtonStyle(compact: true))
            .help(L10n.tr("editor.sub.layer.send_backward"))

            Button {
                viewModel.sendSelectedToBack()
            } label: {
                Image(systemName: "square.3.layers.3d.bottom.filled")
                    .font(.system(size: 11))
                    .frame(width: 18, height: 20)
            }
            .buttonStyle(BSToolbarIconButtonStyle(compact: true))
            .help(L10n.tr("editor.sub.layer.send_to_back"))
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var alignDistributeMenu: some View {
        let canAlign = viewModel.selectedAnnotationCount >= 2
        let canDistribute = viewModel.selectedAnnotationCount >= 3
        return Menu {
            Section(L10n.tr("editor.sub.align.section")) {
                Button {
                    viewModel.alignSelectedAnnotations(.left)
                } label: {
                    Label(L10n.tr("editor.sub.align.left"), systemImage: "align.horizontal.left")
                }
                Button {
                    viewModel.alignSelectedAnnotations(.centerHorizontal)
                } label: {
                    Label(L10n.tr("editor.sub.align.center_h"), systemImage: "align.horizontal.center")
                }
                Button {
                    viewModel.alignSelectedAnnotations(.right)
                } label: {
                    Label(L10n.tr("editor.sub.align.right"), systemImage: "align.horizontal.right")
                }
                Divider()
                Button {
                    viewModel.alignSelectedAnnotations(.top)
                } label: {
                    Label(L10n.tr("editor.sub.align.top"), systemImage: "align.vertical.top")
                }
                Button {
                    viewModel.alignSelectedAnnotations(.centerVertical)
                } label: {
                    Label(L10n.tr("editor.sub.align.center_v"), systemImage: "align.vertical.center")
                }
                Button {
                    viewModel.alignSelectedAnnotations(.bottom)
                } label: {
                    Label(L10n.tr("editor.sub.align.bottom"), systemImage: "align.vertical.bottom")
                }
            }
            .disabled(!canAlign)

            Divider()

            Section(L10n.tr("editor.sub.distribute.section")) {
                Button {
                    viewModel.distributeSelectedAnnotations(.horizontal)
                } label: {
                    Label(L10n.tr("editor.sub.distribute.horizontal"), systemImage: "distribute.horizontal.center")
                }
                Button {
                    viewModel.distributeSelectedAnnotations(.vertical)
                } label: {
                    Label(L10n.tr("editor.sub.distribute.vertical"), systemImage: "distribute.vertical.center")
                }
            }
            .disabled(!canDistribute)
        } label: {
            Image(systemName: "align.horizontal.left")
                .font(.system(size: 11))
                .frame(width: 18, height: 20)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(!canAlign)
        .opacity(canAlign ? 1.0 : 0.45)
        .help(L10n.tr("editor.sub.align_distribute_help"))
    }
}

// MARK: - Bottom Status Bar (28pt)

struct EditorStatusBarView: View {
    @ObservedObject var viewModel: EditorViewModel
    @ObservedObject private var localization = LocalizationManager.shared

    var body: some View {
        HStack(spacing: 8) {
            // Canvas / Selection Size & Resize Popover
            Button {
                viewModel.toggleResizePopover()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "aspectratio")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text(viewModel.formattedSizeString)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(viewModel.isResizePopoverPresented ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06))
                )
                .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
            .buttonStyle(.plain)
            .fixedSize(horizontal: true, vertical: false)
            .help(L10n.tr("editor.toolbar.size_help", viewModel.sizeDescription))
            .popover(isPresented: $viewModel.isResizePopoverPresented, arrowEdge: .top) {
                ResizePopoverView(viewModel: viewModel)
            }

            Divider().frame(height: 14)

            // Hovered Pixel Color & Contrast Checker Popover
            Button {
                viewModel.toggleColorPopover()
            } label: {
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(viewModel.hoveredColor.swiftUIColor)
                        .frame(width: 12, height: 12)
                        .overlay(
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.25), lineWidth: 0.75)
                        )
                    Text(viewModel.formattedHoveredColor)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(viewModel.isColorPopoverPresented ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06))
                )
                .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
            .buttonStyle(.plain)
            .fixedSize(horizontal: true, vertical: false)
            .help(L10n.tr("editor.toolbar.color_helper_help"))
            .popover(isPresented: $viewModel.isColorPopoverPresented, arrowEdge: .top) {
                ColorHelperPopoverView(viewModel: viewModel)
            }

            if viewModel.selectedAnnotationCount > 1 {
                Divider().frame(height: 14)
                Text(L10n.tr("editor.status.selected_count", viewModel.selectedAnnotationCount))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }

            Spacer(minLength: 8)

            // Logarithmic Zoom Controls (0.1x–16.0x) + Zoom Presets Popover
            HStack(spacing: 4) {
                Button {
                    viewModel.zoomOut()
                } label: {
                    Image(systemName: "minus.magnifyingglass")
                        .font(.system(size: 10.5, weight: .medium))
                        .frame(width: 18, height: 18)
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
                .frame(width: 86)
                .controlSize(.mini)
                .help(L10n.tr("editor.status.zoom_slider_help"))

                Button {
                    viewModel.zoomIn()
                } label: {
                    Image(systemName: "plus.magnifyingglass")
                        .font(.system(size: 10.5, weight: .medium))
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(BSToolbarIconButtonStyle(compact: true))
                .help(L10n.tr("editor.zoom.in_help"))

                Button {
                    viewModel.toggleZoomPopover()
                } label: {
                    Text(viewModel.formattedZoomPercentage)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .lineLimit(1)
                        .frame(minWidth: 40)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(viewModel.isZoomPopoverPresented ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06))
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .help(L10n.tr("editor.toolbar.zoom_help"))
                .popover(isPresented: $viewModel.isZoomPopoverPresented, arrowEdge: .top) {
                    ZoomPopoverView(viewModel: viewModel)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 10)
        .frame(height: BSTheme.statusBarHeight)
        .background(BSVisualEffectView(material: .headerView, blendingMode: .withinWindow))
        .environment(\.locale, localization.resolvedLanguage.locale)
    }
}
