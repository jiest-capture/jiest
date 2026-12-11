import AppKit
import CoreGraphics
import Foundation
import SwiftUI

// MARK: - Quick Preview Thumbnail Panel (`SPEC §9`)

@MainActor
final class QuickPreviewWindowController: NSWindowController {
    let captureResult: CaptureResult
    private let preferencesStore: PreferencesStore
    private let system: SystemModuleServices
    private weak var coordinator: (any AppCoordinating)?
    var onDismiss: (@MainActor () -> Void)?

    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var autoDismissTask: Task<Void, Never>?
    private var isHovered: Bool = false

    init(
        result: CaptureResult,
        preferencesStore: PreferencesStore,
        system: SystemModuleServices,
        coordinator: (any AppCoordinating)?
    ) {
        self.captureResult = result
        self.preferencesStore = preferencesStore
        self.system = system
        self.coordinator = coordinator

        let panelWidth: CGFloat = 368
        let panelHeight: CGFloat = 248
        let frame = Self.bottomRightCornerFrame(size: NSSize(width: panelWidth, height: panelHeight))

        let panel = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false

        super.init(window: panel)

        let previewImage = NSImage(
            cgImage: result.image,
            size: NSSize(width: result.image.width, height: result.image.height)
        )
        let rootView = QuickPreviewCardView(
            image: previewImage,
            dimensionsText: "\(result.image.width)×\(result.image.height) px",
            closingMode: preferencesStore.preferences.thumbnailClosingMode,
            makeDragPayload: { [weak self] in
                self?.makeFilePromisePayload()
            },
            onHoverChanged: { [weak self] hovering in
                self?.isHovered = hovering
                if !hovering {
                    self?.scheduleAutoDismissIfNeeded()
                } else {
                    self?.autoDismissTask?.cancel()
                }
            },
            onCopy: { [weak self] in self?.performCopy() },
            onSave: { [weak self] in self?.performSave() },
            onEdit: { [weak self] in self?.performEdit() },
            onOCR: { [weak self] in self?.performOCR() },
            onPin: { [weak self] in self?.performPin() },
            onUpload: { [weak self] in self?.performUpload() },
            onClose: { [weak self] in self?.dismiss() }
        )

        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = []
        panel.contentViewController = hosting
        panel.setFrame(frame, display: true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func present() {
        guard !UIRuntimeEnvironment.isUnitTestHost else { return }
        window?.orderFrontRegardless()
        installAutoDismissMonitorsIfNeeded()
        scheduleAutoDismissIfNeeded()
    }

    func dismiss() {
        removeMonitors()
        autoDismissTask?.cancel()
        autoDismissTask = nil
        window?.orderOut(nil)
        onDismiss?()
    }

    private func installAutoDismissMonitorsIfNeeded() {
        removeMonitors()
        guard preferencesStore.preferences.thumbnailClosingMode == .automatically else { return }

        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let win = self.window else { return }
                if !win.frame.contains(NSEvent.mouseLocation) {
                    self.dismiss()
                }
            }
        }
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, let win = self.window else { return event }
            if event.window !== win {
                self.dismiss()
            }
            return event
        }
    }

    private func scheduleAutoDismissIfNeeded() {
        autoDismissTask?.cancel()
        guard preferencesStore.preferences.thumbnailClosingMode == .automatically else { return }
        autoDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard let self, !Task.isCancelled, !self.isHovered else { return }
            self.dismiss()
        }
    }

    private func removeMonitors() {
        if let monitor = globalMouseMonitor {
            NSEvent.removeMonitor(monitor)
            globalMouseMonitor = nil
        }
        if let monitor = localMouseMonitor {
            NSEvent.removeMonitor(monitor)
            localMouseMonitor = nil
        }
    }

    private func makeFilePromisePayload() -> (provider: NSFilePromiseProvider, previewImage: NSImage?) {
        let provider = system.exportClipboard.makeFilePromiseProvider(
            for: captureResult.image,
            metadata: captureResult.metadata,
            preferences: preferencesStore.preferences
        )
        let preview = NSImage(
            cgImage: captureResult.image,
            size: NSSize(width: captureResult.image.width, height: captureResult.image.height)
        )
        return (provider, preview)
    }

    // MARK: - 7 Quick Actions

    private func performCopy() {
        do {
            try coordinator?.copyRenderedImage(captureResult.image, scaleFactor: captureResult.scaleFactor)
            coordinator?.uiServices.menuBar.flashConfirmationIcon()
            coordinator?.uiServices.editorWindows.showHUDNotification(
                title: L10n.tr("hud.copied_to_clipboard"),
                subtitle: nil,
                systemImage: "doc.on.clipboard",
                actionTitle: nil,
                onAction: nil
            )
            if preferencesStore.preferences.thumbnailClosingMode == .automatically {
                dismiss()
            }
        } catch {
            coordinator?.uiServices.editorWindows.showHUDNotification(
                title: L10n.tr("hud.copy_failed"),
                subtitle: error.localizedDescription,
                systemImage: "exclamationmark.triangle",
                actionTitle: nil,
                onAction: nil
            )
        }
    }

    private func performSave() {
        do {
            let url = try coordinator?.saveRenderedImage(
                captureResult.image,
                metadata: captureResult.metadata,
                customURL: nil
            )
            coordinator?.uiServices.menuBar.flashConfirmationIcon()
            coordinator?.uiServices.editorWindows.showHUDNotification(
                title: L10n.tr("hud.saved"),
                subtitle: url?.lastPathComponent,
                systemImage: "checkmark.circle",
                actionTitle: nil,
                onAction: nil
            )
            if preferencesStore.preferences.thumbnailClosingMode == .automatically {
                dismiss()
            }
        } catch {
            coordinator?.uiServices.editorWindows.showHUDNotification(
                title: L10n.tr("hud.save_failed"),
                subtitle: error.localizedDescription,
                systemImage: "exclamationmark.triangle",
                actionTitle: nil,
                onAction: nil
            )
        }
    }

    private func performEdit() {
        let result = captureResult
        dismiss()
        coordinator?.uiServices.editorWindows.openEditor(for: result)
    }

    private func performOCR() {
        coordinator?.performOCR(on: captureResult.image, region: nil)
    }

    private func performPin() {
        let result = captureResult
        dismiss()
        coordinator?.pinImage(
            result.image,
            scaleFactor: result.scaleFactor,
            title: result.metadata.sourceWindowTitle
        )
    }

    private func performUpload() {
        coordinator?.uploadRenderedImage(captureResult.image, metadata: captureResult.metadata)
    }

    private static func bottomRightCornerFrame(size: NSSize) -> NSRect {
        let mouseLocation = NSEvent.mouseLocation
        let targetScreen = NSScreen.screens.first { $0.frame.contains(mouseLocation) } ?? NSScreen.main
        let visible = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let margin: CGFloat = 20
        return NSRect(
            x: visible.maxX - size.width - margin,
            y: visible.minY + margin,
            width: size.width,
            height: size.height
        )
    }
}

// MARK: - SwiftUI Quick Preview Card

private struct QuickPreviewCardView: View {
    @ObservedObject private var localization = LocalizationManager.shared
    let image: NSImage
    let dimensionsText: String
    let closingMode: ThumbnailClosingMode
    let makeDragPayload: @MainActor () -> (provider: NSFilePromiseProvider, previewImage: NSImage?)?
    let onHoverChanged: (Bool) -> Void
    let onCopy: @MainActor () -> Void
    let onSave: @MainActor () -> Void
    let onEdit: @MainActor () -> Void
    let onOCR: @MainActor () -> Void
    let onPin: @MainActor () -> Void
    let onUpload: @MainActor () -> Void
    let onClose: @MainActor () -> Void

    var body: some View {
        VStack(spacing: 0) {
            // Grip bar & dimensions
            HStack(spacing: 6) {
                Capsule()
                    .fill(Color.primary.opacity(0.25))
                    .frame(width: 28, height: 3.5)
                Spacer()
                Text(dimensionsText)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                Image(systemName: closingMode == .automatically ? "clock" : "pin.circle")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .help(closingMode.displayName)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            // Thumbnail with direct Drag-Out File Promise
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.black.opacity(0.18))
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .padding(4)

                DragOutOverlayRepresentable(
                    tooltip: L10n.tr("quick_preview.drag_tooltip"),
                    providerFactory: makeDragPayload,
                    onClick: onEdit
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 8)

            // 7 Quick Action Buttons
            HStack(spacing: 2) {
                actionButton("doc.on.clipboard", label: L10n.tr("quick_preview.action.copy"), action: onCopy)
                actionButton("square.and.arrow.down", label: L10n.tr("quick_preview.action.save"), action: onSave)
                actionButton("pencil.and.outline", label: L10n.tr("quick_preview.action.edit"), action: onEdit)
                actionButton("text.viewfinder", label: L10n.tr("quick_preview.action.ocr"), action: onOCR)
                actionButton("pin", label: L10n.tr("quick_preview.action.pin"), action: onPin)
                actionButton("icloud.and.arrow.up", label: L10n.tr("quick_preview.action.upload"), action: onUpload)
                actionButton("trash", label: L10n.tr("quick_preview.action.close"), isDestructive: true, action: onClose)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: BSTheme.cornerRadiusLarge, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: BSTheme.cornerRadiusLarge, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.16), lineWidth: 1)
        )
        .padding(4)
        .environment(\.locale, localization.resolvedLanguage.locale)
        .onHover { hovering in
            onHoverChanged(hovering)
        }
    }

    private func actionButton(
        _ symbol: String,
        label: String,
        isDestructive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .medium))
                Text(label)
                    .font(.system(size: 9, weight: .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
            .foregroundStyle(isDestructive ? Color.red : Color.primary)
            .contentShape(Rectangle())
        }
        .buttonStyle(BSToolbarIconButtonStyle(compact: true))
        .help(label)
    }
}
