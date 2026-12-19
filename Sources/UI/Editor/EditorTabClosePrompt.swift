import AppKit

@MainActor
struct EditorTabClosePrompt {
    enum Choice { case current, all, cancel }
    typealias Presenter = @MainActor (NSWindow, EditorTabClosePrompt, @escaping @MainActor (Choice) -> Void) -> Void

    let count: Int
    let unsaved: Int
    let currentIndex: Int
    let title: String
    let thumbnail: NSImage?

    static func present(in window: NSWindow, summary: EditorTabClosePrompt, respond: @escaping @MainActor (Choice) -> Void) {
        let alert = NSAlert()
        alert.messageText = L10n.tr("editor.close.tabs", summary.count, summary.unsaved)
        alert.informativeText = L10n.tr("editor.close.current_info", summary.currentIndex + 1, summary.title)
        if let thumbnail = summary.thumbnail {
            let preview = NSImageView(frame: NSRect(x: 0, y: 0, width: 260, height: 116))
            preview.imageScaling = .scaleProportionallyDown
            preview.image = thumbnail
            alert.accessoryView = preview
        }
        alert.addButton(withTitle: L10n.tr("editor.close.current")).keyEquivalent = "\r"
        alert.addButton(withTitle: L10n.tr("common.cancel")).keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: L10n.tr("editor.close.all")).hasDestructiveAction = true
        if UIRuntimeEnvironment.isUnitTestHost {
            UIRuntimeEnvironment.isolateTestWindow(alert.window)
        }
        alert.beginSheetModal(for: window) { response in
            // AppKit still reports the sheet as attached inside the completion handler.
            DispatchQueue.main.async {
                switch response {
                case .alertFirstButtonReturn: respond(.current)
                case .alertThirdButtonReturn: respond(.all)
                default: respond(.cancel)
                }
            }
        }
    }
}

extension EditorWindowController {
    var tabControllers: [EditorWindowController] {
        guard let windows = window?.tabGroup?.windows else { return [self] }
        return windows.compactMap { $0.windowController as? EditorWindowController }
    }

    func requestTitlebarClose() {
        guard let window, !isWindowClosed, window.attachedSheet == nil else { return }
        let tabs = tabControllers
        guard tabs.count > 1, let index = tabs.firstIndex(where: { $0 === self }) else {
            closeEditorWindow()
            return
        }

        let thumbnail: NSImage?
        if !session.document.outputBlocked,
           let image = try? viewModel.renderCurrentImage(),
           let small = viewModel.canvas.renderer.renderThumbnail(for: image, maxPixelDimension: 520) {
            thumbnail = NSImage(cgImage: small, size: NSSize(width: small.width, height: small.height))
        } else {
            thumbnail = nil
        }
        let summary = EditorTabClosePrompt(
            count: tabs.count,
            unsaved: tabs.filter { $0.session.document.isDirty || $0.session.document.lastSavedURL == nil }.count,
            currentIndex: index,
            title: Self.windowTitle(for: session.document),
            thumbnail: thumbnail
        )
        let confirmedGroup = Set(tabs.map(ObjectIdentifier.init))
        presentTabClosePrompt(window, summary) { [weak self] choice in
            guard let self, !self.isWindowClosed else { return }
            switch choice {
            case .cancel:
                return
            case .current:
                self.closeEditorWindow()
            case .all:
                let liveTabs = self.tabControllers
                // A new capture or a detached tab invalidates the scope of the sheet.
                guard Set(liveTabs.map(ObjectIdentifier.init)) == confirmedGroup else { return }
                self.closeEditorWindow(alsoClosing: liveTabs.filter { $0 !== self })
            }
        }
    }

    func showPendingReview() {
        if let window {
            window.tabGroup?.selectedWindow = window
            if !UIRuntimeEnvironment.isUnitTestHost { window.makeKeyAndOrderFront(nil) }
        }
        viewModel.coordinator?.uiServices.editorWindows.showHUDNotification(
            title: L10n.tr("editor.close.review"),
            subtitle: nil,
            systemImage: "exclamationmark.shield",
            actionTitle: L10n.tr("editor.redact.title"),
            onAction: { [weak self] in
                guard let self, !self.isWindowClosed, self.session.document.outputBlocked else { return }
                self.window?.makeKeyAndOrderFront(nil)
                self.viewModel.presentAutoRedactPopover()
            }
        )
    }

    func showCloseRetry(retry: @escaping @MainActor () -> Void) {
        guard let window, !UIRuntimeEnvironment.isUnitTestHost else { return }
        let alert = NSAlert()
        alert.messageText = L10n.tr("hud.copy_failed")
        alert.informativeText = L10n.tr("editor.close.retry_info")
        alert.addButton(withTitle: L10n.tr("hud.retry"))
        alert.addButton(withTitle: L10n.tr("editor.close.edit")).keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn {
                DispatchQueue.main.async { retry() }
            }
        }
    }
}
