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

    private(set) var activeEditorController: EditorWindowController?
    private(set) var preferencesController: PreferencesWindowController?
    private(set) var uploadsController: UploadsWindowController?
    private(set) var quickPreviewController: QuickPreviewWindowController?
    private(set) var permissionController: PermissionOnboardingWindowController?
    private(set) var isEditorTemporarilyHidden: Bool = false
    let hudController = HUDNotificationController()

    private var lastOpenedID: UUID?
    private var activeSessionCancellable: AnyCancellable?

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
        dismissQuickPreviewThumbnail()
        lastOpenedID = document.id

        // Save edits of previous active session back to session history and capture stack before switching
        if let currentDoc = activeEditorController?.session.document, currentDoc.id != document.id {
            system.sessionHistory.updateCurrent(currentDoc)
            coordinator?.uiServices.captureStack.updateDocument(currentDoc)
        }

        let prefs = preferencesStore.preferences
        let session = canvas.sessionProvider.makeSession(
            for: document,
            defaultStyle: prefs.defaultAnnotationStyle,
            measurementUnit: prefs.measurementUnit,
            snapToObjects: prefs.snapToObjects,
            tools: tools
        )

        // Reuse frame or replace cleanly without stacking stale windows
        let previousController = activeEditorController
        let controller = EditorWindowController(
            session: session,
            preferencesStore: preferencesStore,
            canvas: canvas,
            tools: tools,
            system: system,
            coordinator: coordinator
        )
        controller.onWindowClosed = { [weak self, weak controller] in
            guard let self, let controller else { return }
            let latestDoc = controller.session.document
            self.coordinator?.uiServices.captureStack.updateDocument(latestDoc)
            if self.activeEditorController === controller {
                self.system.sessionHistory.updateCurrent(latestDoc)
            }
        }

        // Live-sync every annotation (arrows, comments, blur, crop, backdrop) back to SessionHistory & CaptureStack
        activeSessionCancellable = session.stateDidChange
            .receive(on: RunLoop.main)
            .sink { [weak self, weak session] _ in
                guard let self, let latestDoc = session?.document else { return }
                self.system.sessionHistory.updateCurrent(latestDoc)
                self.coordinator?.uiServices.captureStack.updateDocument(latestDoc)
            }

        activeEditorController = controller
        previousController?.close()
        controller.presentWindow()
    }

    func bringEditorToFront() {
        isEditorTemporarilyHidden = false
        if let activeEditorController {
            activeEditorController.presentWindow()
        }
    }

    func setEditorHidden(_ hidden: Bool) {
        isEditorTemporarilyHidden = hidden
        guard !UIRuntimeEnvironment.isUnitTestHost else { return }
        if hidden {
            activeEditorController?.window?.orderOut(nil)
        } else {
            activeEditorController?.presentWindow()
        }
    }

    func openPreferences(initialTab: PreferencesTab?) {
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
        dismissQuickPreviewThumbnail()
        lastOpenedID = result.id

        let controller = QuickPreviewWindowController(
            result: result,
            preferencesStore: preferencesStore,
            system: system,
            coordinator: coordinator
        )
        controller.onDismiss = { [weak self, weak controller] in
            guard let self, let controller else { return }
            if self.quickPreviewController === controller {
                self.quickPreviewController = nil
            }
        }
        quickPreviewController = controller
        controller.present()
    }

    func dismissQuickPreviewThumbnail() {
        guard let existing = quickPreviewController else { return }
        quickPreviewController = nil
        existing.dismiss()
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
