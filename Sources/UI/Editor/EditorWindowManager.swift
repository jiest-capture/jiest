import AppKit
import Combine
import Foundation
import UserNotifications

/// Central manager for the Main Editor Window, Quick Preview Thumbnail, 4-Tab Preferences Window,
/// Uploads Window, Custom HUD Notifications, and Permission Onboarding Sheet (`EditorWindowManaging`).
@MainActor
final class EditorWindowManager: EditorWindowManaging {
    private let preferencesStore: PreferencesStore
    private let canvas: CanvasModuleServices
    private let tools: ToolsModuleServices
    private let system: SystemModuleServices
    private weak var coordinator: (any AppCoordinating)?

    private(set) var editorControllers: [EditorWindowController] = []
    private(set) var activeEditorController: EditorWindowController?
    private(set) var preferencesController: PreferencesWindowController?
    private(set) var uploadsController: UploadsWindowController?
    private(set) var quickPreviewController: QuickPreviewWindowController?
    private var quickPreviewStack: [QuickPreviewWindowController] = []
    private(set) var permissionController: PermissionOnboardingWindowController?
    private(set) var isEditorTemporarilyHidden: Bool = false
    let hudController = HUDNotificationController()

    private var lastOpenedID: UUID?
    private var sessionCancellables: [ObjectIdentifier: AnyCancellable] = [:]

    var activeSession: (any CanvasSessionControlling)? {
        activeEditorController?.session
    }

    var activeSessionID: UUID? {
        activeSession?.sessionID ?? lastOpenedID
    }

    init(
        preferencesStore: PreferencesStore,
        canvas: CanvasModuleServices,
        tools: ToolsModuleServices,
        system: SystemModuleServices
    ) {
        self.preferencesStore = preferencesStore
        self.canvas = canvas
        self.tools = tools
        self.system = system
    }

    func configure(coordinator: any AppCoordinating) {
        self.coordinator = coordinator
        if !UIRuntimeEnvironment.isUnitTestHost {
            BSAppearanceMode.loadCurrent().apply()
        }
    }

    func openEditor(for result: CaptureResult) {
        let doc = ScreenshotDocument(
            captureResult: result,
            defaultBackdrop: preferencesStore.preferences.defaultBackdrop
        )
        openEditor(for: doc)
    }

    func openEditor(for document: ScreenshotDocument) {
        switch preferencesStore.preferences.editorWindowMode {
        case .multiWindow:
            openEditorInNewWindow(for: document)
            return
        case .tabbed:
            openEditorTabbed(for: document)
            return
        case .singleReuse:
            if activeSession?.document.outputBlocked == true || activeEditorController?.isSavingToClose == true ||
               activeEditorController?.window?.attachedSheet != nil {
                openEditorInNewWindow(for: document)
                return
            }
            break
        }
        dismissQuickPreviewThumbnail()
        lastOpenedID = document.id

        // Save edits of previous active session back to session history and capture stack before switching
        if let currentDoc = activeEditorController?.session.document, currentDoc.id != document.id {
            system.sessionHistory.updateCurrent(currentDoc)
            coordinator?.uiServices.captureStack.updateDocument(currentDoc)
        }

        // Default single-window reuse: preserve active window frame & present replacement before closing previous
        let previousController = activeEditorController
        let initialFrameOverride: NSRect?
        if let previousFrame = previousController?.window?.frame,
           previousFrame.width >= 600,
           previousFrame.height >= 420 {
            initialFrameOverride = previousFrame
        } else {
            initialFrameOverride = nil
        }

        if !UIRuntimeEnvironment.isUnitTestHost {
            StandaloneWindowPolicy.shared.prepareForRegularPresentation()
        }
        let controller = makeEditorController(for: document, initialFrameOverride: initialFrameOverride)
        editorControllers.append(controller)
        activeEditorController = controller
        controller.presentWindow()

        if let previousController, previousController !== controller {
            editorControllers.removeAll { $0 === previousController }
            sessionCancellables.removeValue(forKey: ObjectIdentifier(previousController))
            previousController.close()
        }
    }

    func openEditorInNewWindow(for result: CaptureResult) {
        let doc = ScreenshotDocument(
            captureResult: result,
            defaultBackdrop: preferencesStore.preferences.defaultBackdrop
        )
        openEditorInNewWindow(for: doc)
    }

    func openEditorInNewWindow(for document: ScreenshotDocument) {
        dismissQuickPreviewThumbnail()
        lastOpenedID = document.id

        let referenceFrame = activeEditorController?.window?.frame ?? editorControllers.last?.window?.frame
        let cascadedFrame = computeCascadedFrame(from: referenceFrame, for: document)
        if !UIRuntimeEnvironment.isUnitTestHost {
            StandaloneWindowPolicy.shared.prepareForRegularPresentation()
        }
        let controller = makeEditorController(for: document, initialFrameOverride: cascadedFrame)
        editorControllers.append(controller)
        activeEditorController = controller
        controller.presentWindow()
    }

    private func openEditorTabbed(for document: ScreenshotDocument) {
        dismissQuickPreviewThumbnail()
        lastOpenedID = document.id
        if let host = activeEditorController?.window {
            host.tabbingMode = .preferred
            let controller = makeEditorController(for: document, initialFrameOverride: host.frame)
            controller.window?.tabbingMode = .preferred
            controller.window?.tabbingIdentifier = "jiest.editor"
            host.tabbingIdentifier = "jiest.editor"
            editorControllers.append(controller)
            activeEditorController = controller
            if let newWindow = controller.window {
                host.addTabbedWindow(newWindow, ordered: .above)
                host.tabGroup?.selectedWindow = newWindow
            }
            controller.presentWindow()
            return
        }
        openEditorInNewWindow(for: document)
    }

    private func makeEditorController(
        for document: ScreenshotDocument,
        initialFrameOverride: NSRect?
    ) -> EditorWindowController {
        let prefs = preferencesStore.preferences
        let session = canvas.sessionProvider.makeSession(
            for: document,
            defaultStyle: prefs.defaultAnnotationStyle,
            measurementUnit: prefs.measurementUnit,
            snapToObjects: prefs.snapToObjects,
            tools: tools
        )
        let controller = EditorWindowController(
            session: session,
            preferencesStore: preferencesStore,
            canvas: canvas,
            tools: tools,
            system: system,
            coordinator: coordinator,
            initialFrameOverride: initialFrameOverride
        )
        let controllerKey = ObjectIdentifier(controller)

        controller.onWindowDidBecomeKey = { [weak self, weak controller] in
            guard let self, let controller, !controller.isWindowClosed else { return }
            self.activeEditorController = controller
            self.lastOpenedID = controller.session.document.id
        }

        controller.viewModel.onRequestOpenInNewWindow = { [weak self, weak controller] in
            guard let self, let controller else { return }
            self.openEditorInNewWindow(for: controller.session.document)
        }

        controller.onWindowClosed = { [weak self, weak controller] in
            guard let self, let controller else { return }
            let latestDoc = controller.session.document
            self.coordinator?.uiServices.captureStack.updateDocument(latestDoc)
            let wasActive = (self.activeEditorController === controller)
            if wasActive || self.system.sessionHistory.allDocuments().contains(where: { $0.id == latestDoc.id }) {
                self.system.sessionHistory.updateCurrent(latestDoc)
            }
            self.editorControllers.removeAll { $0 === controller }
            self.sessionCancellables.removeValue(forKey: controllerKey)
            if wasActive {
                let selected = controller.window?.tabGroup?.selectedWindow?.windowController as? EditorWindowController
                let sibling = controller.tabControllers.first { !$0.isWindowClosed }
                self.activeEditorController = selected?.isWindowClosed == false
                    ? selected : (sibling ?? self.editorControllers.last)
                if let nextActive = self.activeEditorController {
                    self.lastOpenedID = nextActive.session.document.id
                }
            }
        }

        // Live-sync every annotation (arrows, comments, blur, crop, backdrop) back to SessionHistory & CaptureStack
        sessionCancellables[controllerKey] = session.stateDidChange
            .receive(on: RunLoop.main)
            .sink { [weak self, weak controller, weak session] _ in
                guard let self, let controller, let latestDoc = session?.document else { return }
                self.coordinator?.uiServices.captureStack.updateDocument(latestDoc)
                if self.activeEditorController === controller {
                    self.system.sessionHistory.updateCurrent(latestDoc)
                }
            }

        return controller
    }

    private func computeCascadedFrame(from referenceFrame: NSRect?, for document: ScreenshotDocument) -> NSRect {
        let baseFrame: NSRect
        if let referenceFrame, referenceFrame.width >= 600, referenceFrame.height >= 420 {
            baseFrame = referenceFrame
        } else {
            baseFrame = EditorWindowController.computeInitialFrame(
                for: document,
                largerWindow: preferencesStore.preferences.largerDefaultWindow
            )
        }
        guard referenceFrame != nil else { return baseFrame }

        let referenceCenter = NSPoint(x: baseFrame.midX, y: baseFrame.midY)
        let targetScreen = NSScreen.screens.first(where: { $0.frame.contains(referenceCenter) })
            ?? EditorWindowController.resolveTargetScreen(for: document)
        let visible = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let step: CGFloat = 28
        var nextX = baseFrame.origin.x + step
        var nextY = baseFrame.origin.y - step

        if nextX + baseFrame.width > visible.maxX {
            nextX = visible.minX + step
        }
        if nextY < visible.minY {
            nextY = max(visible.minY, visible.maxY - baseFrame.height - step)
        }
        return NSRect(x: nextX, y: nextY, width: baseFrame.width, height: baseFrame.height)
    }

    func bringEditorToFront() {
        isEditorTemporarilyHidden = false
        if activeEditorController == nil {
            activeEditorController = editorControllers.last
        }
        if let activeEditorController {
            activeEditorController.presentWindow()
        }
    }

    @discardableResult
    func bringAnyOpenStandaloneWindowToFront() -> Bool {
        var candidates: [(window: NSWindow, isVisible: Bool, bringToFront: @MainActor () -> Void)] = []

        if let active = activeEditorController, active.isOpenForReopen, let window = active.window {
            candidates.append((window, !window.isMiniaturized, { [weak active] in
                active?.presentWindow()
            }))
        }
        for controller in editorControllers where controller !== activeEditorController && controller.isOpenForReopen {
            if let window = controller.window {
                candidates.append((window, !window.isMiniaturized, { [weak controller] in
                    controller?.presentWindow()
                }))
            }
        }
        if let prefs = preferencesController, prefs.isOpenForReopen, let window = prefs.window {
            candidates.append((window, !window.isMiniaturized, { [weak prefs] in
                prefs?.bringToFront()
            }))
        }
        if let uploads = uploadsController, uploads.isOpenForReopen, let window = uploads.window {
            candidates.append((window, !window.isMiniaturized, { [weak uploads] in
                uploads?.bringToFront()
            }))
        }
        if let perms = permissionController, perms.isOpenForReopen, let window = perms.window {
            candidates.append((window, !window.isMiniaturized, { [weak perms] in
                perms?.bringToFront()
            }))
        }

        guard !candidates.isEmpty else { return false }

        let focused = StandaloneWindowPolicy.shared.mostRecentlyFocusedWindow
        if let focused,
           let matchedVisible = candidates.first(where: { $0.window === focused && $0.isVisible }) {
            matchedVisible.bringToFront()
            return true
        }

        if !UIRuntimeEnvironment.isUnitTestHost {
            let ordered = NSApp.orderedWindows
            for orderedWindow in ordered {
                if let match = candidates.first(where: { $0.window === orderedWindow && $0.isVisible }) {
                    match.bringToFront()
                    return true
                }
            }
        }

        if let firstVisible = candidates.first(where: { $0.isVisible }) {
            firstVisible.bringToFront()
            return true
        }

        if let focused,
           let matchedMiniaturized = candidates.first(where: { $0.window === focused }) {
            matchedMiniaturized.bringToFront()
            return true
        }

        candidates.first?.bringToFront()
        return true
    }

    func setEditorHidden(_ hidden: Bool) {
        isEditorTemporarilyHidden = hidden
        guard !UIRuntimeEnvironment.isUnitTestHost else { return }
        if hidden {
            for controller in editorControllers where !controller.isWindowClosed {
                controller.window?.orderOut(nil)
            }
        } else {
            for controller in editorControllers where !controller.isWindowClosed && controller !== activeEditorController {
                controller.window?.orderFront(nil)
            }
            activeEditorController?.presentWindow()
        }
    }

    func openPreferences(initialTab: PreferencesTab?) {
        if !UIRuntimeEnvironment.isUnitTestHost {
            StandaloneWindowPolicy.shared.prepareForRegularPresentation()
        }
        let controller: PreferencesWindowController
        if let existing = preferencesController {
            controller = existing
        } else {
            controller = PreferencesWindowController(
                initialTab: initialTab ?? .general,
                preferencesStore: preferencesStore,
                tools: tools,
                system: system,
                coordinator: coordinator
            )
            preferencesController = controller
        }
        controller.present(tab: initialTab)
    }

    func openUploadsWindow() {
        if !UIRuntimeEnvironment.isUnitTestHost {
            StandaloneWindowPolicy.shared.prepareForRegularPresentation()
        }
        let controller: UploadsWindowController
        if let existing = uploadsController {
            controller = existing
        } else {
            controller = UploadsWindowController(system: system, coordinator: coordinator)
            uploadsController = controller
        }
        controller.present()
    }

    func showQuickPreviewThumbnail(for result: CaptureResult) {
        lastOpenedID = result.id
        let limit = max(1, preferencesStore.preferences.quickPreviewMaxStackCount)
        while quickPreviewStack.count >= limit {
            let oldest = quickPreviewStack.removeFirst()
            if quickPreviewController === oldest {
                quickPreviewController = quickPreviewStack.last
            }
            oldest.dismiss()
        }

        let controller = QuickPreviewWindowController(
            result: result,
            preferencesStore: preferencesStore,
            system: system,
            coordinator: coordinator
        )
        controller.stackSlot = quickPreviewStack.count
        controller.onDismiss = { [weak self, weak controller] in
            guard let self, let controller else { return }
            self.quickPreviewStack.removeAll { $0 === controller }
            if self.quickPreviewController === controller {
                self.quickPreviewController = self.quickPreviewStack.last
            }
        }
        quickPreviewStack.append(controller)
        quickPreviewController = controller
        controller.present()
    }

    func dismissQuickPreviewThumbnail() {
        let existing = quickPreviewStack
        quickPreviewStack.removeAll()
        quickPreviewController = nil
        existing.forEach { $0.dismiss() }
    }

    func showHUDNotification(
        title: String,
        subtitle: String?,
        systemImage: String?,
        actionTitle: String?,
        onAction: (@MainActor () -> Void)?
    ) {
        let style = preferencesStore.preferences.confirmationStyle
        if style == .none && actionTitle == nil {
            return
        }

        if style == .systemNotification && actionTitle == nil {
            deliverSystemNotificationWithFallback(
                title: title,
                subtitle: subtitle,
                systemImage: systemImage
            )
            return
        }

        hudController.show(
            title: title,
            subtitle: subtitle,
            systemImage: systemImage,
            actionTitle: actionTitle,
            onAction: onAction
        )
    }

    private func deliverSystemNotificationWithFallback(
        title: String,
        subtitle: String?,
        systemImage: String?
    ) {
        // Record latest HUD text for testability and fall back cleanly in unit-test or unbundled contexts.
        guard !UIRuntimeEnvironment.isUnitTestHost,
              Bundle.main.bundleURL.pathExtension == "app",
              Bundle.main.bundleIdentifier != nil else {
            hudController.show(
                title: title,
                subtitle: subtitle,
                systemImage: systemImage,
                actionTitle: nil,
                onAction: nil
            )
            return
        }

        let center = UNUserNotificationCenter.current()
        Task { @MainActor [weak self] in
            let settings = await center.notificationSettings()
            var authorized = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
            if settings.authorizationStatus == .notDetermined {
                authorized = (try? await center.requestAuthorization(options: [.alert])) ?? false
            }

            guard authorized else {
                self?.hudController.show(
                    title: title,
                    subtitle: subtitle,
                    systemImage: systemImage,
                    actionTitle: nil,
                    onAction: nil
                )
                return
            }

            let content = UNMutableNotificationContent()
            content.title = title
            if let subtitle, !subtitle.isEmpty {
                content.body = subtitle
            }
            let request = UNNotificationRequest(
                identifier: "jiest.\(UUID().uuidString)",
                content: content,
                trigger: nil
            )
            do {
                try await center.add(request)
            } catch {
                self?.hudController.show(
                    title: title,
                    subtitle: subtitle,
                    systemImage: systemImage,
                    actionTitle: nil,
                    onAction: nil
                )
            }
        }
    }

    func showPermissionSheet(missingScreenRecording: Bool, missingAccessibility: Bool) {
        if !UIRuntimeEnvironment.isUnitTestHost {
            StandaloneWindowPolicy.shared.prepareForRegularPresentation()
        }
        if let existing = permissionController, existing.isOpenForReopen {
            existing.viewModel.updateMissingFlags(
                missingScreenRecording: missingScreenRecording,
                missingAccessibility: missingAccessibility
            )
            existing.present()
            return
        }
        permissionController?.close()
        let controller = PermissionOnboardingWindowController(
            missingScreenRecording: missingScreenRecording,
            missingAccessibility: missingAccessibility,
            preferencesStore: preferencesStore,
            coordinator: coordinator
        )
        permissionController = controller
        controller.present()
    }
}
