import AppKit
import Combine
import Foundation
import SwiftUI

/// Native macOS status-bar icon, full Jiest capture menu with live shortcut equivalents,
/// confirmation checkmark flash, and Library Popover (`MenuBarManaging`, SPEC §10).
@MainActor
final class MenuBarManager: NSObject, MenuBarManaging, NSMenuDelegate {
    private let preferencesStore: PreferencesStore
    private let canvas: CanvasModuleServices
    private let tools: ToolsModuleServices
    private let system: SystemModuleServices

    private weak var coordinator: (any AppCoordinating)?
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var libraryViewModel: LibraryPopoverViewModel?
    private var confirmationFlashTask: Task<Void, Never>?
    private var languageCancellable: AnyCancellable?
    private var vaultStateCancellable: AnyCancellable?

    private(set) var currentMenu: NSMenu = NSMenu(title: L10n.tr("app.name"))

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
        super.init()

        languageCancellable = NotificationCenter.default.publisher(for: .jiestLanguageDidChange)
            .sink { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.handleLanguageDidChange()
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.handleLanguageDidChange()
                    }
                }
            }

        vaultStateCancellable = system.redactionRulesVault.$runtimeState
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.refreshMenu()
            }
    }

    private func handleLanguageDidChange() {
        if let button = statusItem?.button {
            button.toolTip = L10n.tr("menubar.tooltip")
            button.image?.accessibilityDescription = L10n.tr("app.name")
        }
        libraryViewModel?.refreshLocalizedStatusMessage()
        refreshMenu()
    }

    func install(coordinator: any AppCoordinating) {
        self.coordinator = coordinator
        libraryViewModel?.updateCoordinator(coordinator)

        if statusItem == nil && !UIRuntimeEnvironment.isUnitTestHost {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            if let button = item.button {
                button.image = Self.makeTemplateStatusIcon(named: "camera.viewfinder", description: L10n.tr("app.name"))
                button.target = self
                button.action = #selector(handleStatusItemClick(_:))
                button.sendAction(on: [.leftMouseUp, .rightMouseUp])
                button.toolTip = L10n.tr("menubar.tooltip")
            }
            statusItem = item
        }
        refreshMenu()
    }

    func updateVisibility(isHidden: Bool) {
        statusItem?.isVisible = !isHidden
        if isHidden {
            popover?.performClose(nil)
        }
    }

    func refreshMenu() {
        currentMenu = buildMenu()
        updateRecordingStatusIcon()
    }

    private func updateRecordingStatusIcon() {
        guard let button = statusItem?.button else { return }
        if coordinator?.isScreenRecording == true {
            let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
                .applying(.init(paletteColors: [.systemRed]))
            let img = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "Recording")?
                .withSymbolConfiguration(config)
            img?.isTemplate = false
            button.image = img
        } else {
            button.image = Self.makeTemplateStatusIcon(
                named: "camera.viewfinder",
                description: L10n.tr("app.name")
            )
        }
    }

    func flashConfirmationIcon() {
        guard let button = statusItem?.button else { return }
        confirmationFlashTask?.cancel()
        button.image = Self.makeTemplateStatusIcon(named: "checkmark.circle.fill", description: L10n.tr("menubar.completed"))
        confirmationFlashTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled else { return }
            self?.updateRecordingStatusIcon()
        }
    }

    func showLibraryPopover() {
        showLibraryPopover(initialQuery: nil)
    }

    func showLibraryPopover(initialQuery: String?) {
        let vm = ensureLibraryViewModel()
        let trimmedQuery = initialQuery?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasInitialQuery = trimmedQuery.map { !$0.isEmpty } ?? false

        if let trimmedQuery, !trimmedQuery.isEmpty {
            vm.applyInitialSearchQuery(trimmedQuery)
        } else {
            vm.reload()
        }

        guard !UIRuntimeEnvironment.isUnitTestHost else { return }

        if let existing = popover, existing.isShown {
            if hasInitialQuery {
                NSApp.activate(ignoringOtherApps: true)
                existing.contentViewController?.view.window?.makeKeyAndOrderFront(nil)
            } else {
                existing.performClose(nil)
            }
            return
        }

        let pop = ensurePopover(viewModel: vm)
        if let button = statusItem?.button, statusItem?.isVisible == true {
            NSApp.activate(ignoringOtherApps: true)
            pop.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        } else {
            coordinator?.bringEditorToFront()
        }
    }

    /// Builds the complete Jiest menu populated with live shortcut key equivalents from `PreferencesStore`.
    func buildMenu() -> NSMenu {
        let menu = NSMenu(title: L10n.tr("app.name"))
        menu.autoenablesItems = false
        menu.delegate = self

        let hotkeys = preferencesStore.preferences.hotkeys
        let defaultDelay = preferencesStore.preferences.defaultDelaySeconds

        if coordinator?.isScreenRecording == true {
            let stopRec = makeItem(
                title: L10n.tr("menubar.stop_screen_recording"),
                symbol: "stop.circle.fill",
                action: #selector(stopRecording),
                hotkey: hotkeys[.toggleRecording]
            )
            menu.addItem(stopRec)
            menu.addItem(.separator())
        }

        let ghostCount = coordinator?.uiServices.pinnedWindows.activeClickThroughCount ?? 0
        if ghostCount > 0 {
            menu.addItem(makeItem(
                title: L10n.tr("menubar.exit_all_click_through_count", ghostCount),
                symbol: "hand.point.up.left.fill",
                action: #selector(disableAllClickThrough),
                hotkey: hotkeys[.disableAllClickThrough]
            ))
            menu.addItem(.separator())
        }

        if system.redactionRulesVault.runtimeState.needsUnlock {
            menu.addItem(makeItem(
                title: L10n.tr("menubar.unlock_redaction_rules"),
                symbol: "lock.fill",
                action: #selector(unlockRedactionRules),
                hotkey: nil
            ))
            menu.addItem(.separator())
        }

        menu.addItem(makeItem(
            title: L10n.tr("menubar.capture_fullscreen"),
            symbol: "macwindow.on.rectangle",
            action: #selector(captureFullscreen),
            hotkey: hotkeys[.captureFullscreen]
        ))
        menu.addItem(makeItem(
            title: L10n.tr("menubar.capture_area"),
            symbol: "viewfinder",
            action: #selector(captureArea),
            hotkey: hotkeys[.captureArea]
        ))
        menu.addItem(makeItem(
            title: L10n.tr("menubar.repeat_area"),
            symbol: "arrow.counterclockwise",
            action: #selector(repeatArea),
            hotkey: hotkeys[.repeatLastArea]
        ))
        menu.addItem(makeItem(
            title: L10n.tr("menubar.capture_active_window"),
            symbol: "macwindow",
            action: #selector(captureActiveWindow),
            hotkey: hotkeys[.captureActiveWindow]
        ))
        menu.addItem(makeItem(
            title: L10n.tr("menubar.scrolling_capture"),
            symbol: "arrow.down.doc",
            action: #selector(captureScrollingDown),
            hotkey: hotkeys[.captureScrollingDown]
        ))
        menu.addItem(makeItem(
            title: L10n.tr("menubar.reverse_scrolling_capture"),
            symbol: "arrow.up.doc",
            action: #selector(captureScrollingUp),
            hotkey: hotkeys[.captureScrollingUp]
        ))
        menu.addItem(makeItem(
            title: L10n.tr("menubar.horizontal_scrolling_capture"),
            symbol: "arrow.right.doc",
            action: #selector(captureScrollingRight),
            hotkey: nil
        ))

        // Screen Recording submenu
        let recordItem = makeItem(
            title: L10n.tr("menubar.screen_recording"),
            symbol: "record.circle",
            action: #selector(recordAreaMP4),
            hotkey: coordinator?.isScreenRecording == true ? nil : hotkeys[.toggleRecording]
        )
        let recordSubmenu = NSMenu(title: L10n.tr("menubar.screen_recording"))
        recordSubmenu.addItem(makeItem(
            title: L10n.tr("menubar.record_area_mp4"),
            symbol: "rectangle.dashed.badge.record",
            action: #selector(recordAreaMP4),
            hotkey: nil
        ))
        recordSubmenu.addItem(makeItem(
            title: L10n.tr("menubar.record_fullscreen_mp4"),
            symbol: "display",
            action: #selector(recordFullscreenMP4),
            hotkey: nil
        ))
        recordSubmenu.addItem(makeItem(
            title: L10n.tr("menubar.record_area_gif"),
            symbol: "photo.on.rectangle",
            action: #selector(recordAreaGIF),
            hotkey: nil
        ))
        recordSubmenu.addItem(makeItem(
            title: L10n.tr("menubar.record_window"),
            symbol: "macwindow",
            action: #selector(recordWindowMP4),
            hotkey: nil
        ))
        recordItem.submenu = recordSubmenu
        menu.addItem(recordItem)

        // Delayed Capture item with 3s / 5s / 10s presets submenu
        let delayedItem = makeItem(
            title: L10n.tr("menubar.delayed_capture_seconds", defaultDelay),
            symbol: "timer",
            action: #selector(captureDelayedDefault),
            hotkey: hotkeys[.captureDelayed]
        )
        let delayedSubmenu = NSMenu(title: L10n.tr("menubar.delayed_capture"))
        for seconds in [3, 5, 10] {
            let preset = NSMenuItem(
                title: L10n.tr("common.seconds_count", seconds),
                action: #selector(captureDelayedPreset(_:)),
                keyEquivalent: ""
            )
            preset.target = self
            preset.tag = seconds
            delayedSubmenu.addItem(preset)
        }
        delayedItem.submenu = delayedSubmenu
        menu.addItem(delayedItem)

        let stackState = coordinator?.uiServices.captureStack.state ?? .idle
        let stackCount = coordinator?.uiServices.captureStack.items.count ?? 0
        let stackTitle = stackState.isRecording
            ? L10n.tr("menubar.capture_stack_finish", stackCount)
            : L10n.tr("menubar.capture_stack_start")
        let stackItem = makeItem(
            title: stackTitle,
            symbol: stackState.isRecording ? "square.stack.3d.up.fill" : "square.stack.3d.up",
            action: #selector(toggleCaptureStack),
            hotkey: hotkeys[.toggleCaptureStack]
        )
        stackItem.state = stackState.isRecording ? .on : .off
        menu.addItem(stackItem)

        menu.addItem(.separator())

        menu.addItem(makeItem(
            title: L10n.tr("menubar.ocr_text"),
            symbol: "text.viewfinder",
            action: #selector(captureOCR),
            hotkey: hotkeys[.instantOCR]
        ))
        menu.addItem(makeItem(
            title: L10n.tr("menubar.screen_color_picker"),
            symbol: "eyedropper",
            action: #selector(startColorPicker),
            hotkey: nil
        ))
        menu.addItem(makeItem(
            title: L10n.tr("menubar.screen_pixel_ruler"),
            symbol: "ruler",
            action: #selector(startPixelRuler),
            hotkey: nil
        ))

        menu.addItem(.separator())

        menu.addItem(makeItem(
            title: L10n.tr("menubar.load_from_clipboard"),
            symbol: "doc.on.clipboard",
            action: #selector(openClipboard),
            hotkey: hotkeys[.loadFromClipboard]
        ))
        menu.addItem(makeItem(
            title: L10n.tr("menubar.open_file"),
            symbol: "folder",
            action: #selector(openFile),
            hotkey: nil
        ))

        menu.addItem(.separator())

        menu.addItem(makeItem(
            title: L10n.tr("menubar.show_editor"),
            symbol: "macwindow.badge.plus",
            action: #selector(showEditor),
            hotkey: hotkeys[.showApp]
        ))

        let prevItem = makeItem(
            title: L10n.tr("menubar.restore_previous_pic"),
            symbol: "chevron.backward.circle",
            action: #selector(restorePrevious),
            hotkey: nil
        )
        prevItem.isEnabled = system.sessionHistory.canRestorePrevious
        menu.addItem(prevItem)

        let nextItem = makeItem(
            title: L10n.tr("menubar.go_to_next_pic"),
            symbol: "chevron.forward.circle",
            action: #selector(goNext),
            hotkey: nil
        )
        nextItem.isEnabled = system.sessionHistory.canGoToNext
        menu.addItem(nextItem)

        menu.addItem(makeItem(
            title: L10n.tr("menubar.recent_library"),
            symbol: "photo.on.rectangle.angled",
            action: #selector(showLibrary),
            hotkey: hotkeys[.openLibrary]
        ))
        menu.addItem(makeItem(
            title: L10n.tr("menubar.uploads"),
            symbol: "icloud.and.arrow.up",
            action: #selector(showUploads),
            hotkey: nil
        ))

        menu.addItem(.separator())

        menu.addItem(makeItem(
            title: L10n.tr("menubar.permissions"),
            symbol: "lock.shield",
            action: #selector(openPermissions),
            hotkey: nil
        ))

        let prefsItem = makeItem(
            title: L10n.tr("menubar.preferences"),
            symbol: "gearshape",
            action: #selector(openPreferences),
            hotkey: nil
        )
        prefsItem.keyEquivalent = ","
        prefsItem.keyEquivalentModifierMask = [.command]
        menu.addItem(prefsItem)

        let quitItem = makeItem(
            title: L10n.tr("menubar.quit"),
            symbol: "power",
            action: #selector(quitApp),
            hotkey: nil
        )
        quitItem.keyEquivalent = "q"
        quitItem.keyEquivalentModifierMask = [.command]
        menu.addItem(quitItem)

        return menu
    }

    // MARK: - Helpers

    private func ensureLibraryViewModel() -> LibraryPopoverViewModel {
        if let existing = libraryViewModel {
            existing.updateCoordinator(coordinator)
            return existing
        }
        let vm = LibraryPopoverViewModel(
            preferencesStore: preferencesStore,
            canvas: canvas,
            tools: tools,
            system: system,
            coordinator: coordinator
        )
        vm.onPopoverSizeChanged = { [weak self] size in
            self?.popover?.contentSize = size
        }
        vm.onDismissPopover = { [weak self] in
            self?.popover?.performClose(nil)
        }
        libraryViewModel = vm
        return vm
    }

    private func ensurePopover(viewModel: LibraryPopoverViewModel) -> NSPopover {
        if let existing = popover {
            existing.contentSize = viewModel.popoverSize
            return existing
        }
        let pop = NSPopover()
        pop.behavior = .transient
        pop.animates = true
        pop.contentSize = viewModel.popoverSize
        pop.contentViewController = NSHostingController(rootView: LibraryPopoverView(viewModel: viewModel))
        popover = pop
        return pop
    }

    private static func makeTemplateStatusIcon(named symbolName: String, description: String) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: description)?
            .withSymbolConfiguration(config)
        img?.isTemplate = true
        return img
    }

    private func makeItem(
        title: String,
        symbol: String,
        action: Selector,
        hotkey: KeyCombo?
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        if let hotkey {
            let eq = ShortcutFormatting.menuKeyEquivalent(for: hotkey)
            item.keyEquivalent = eq.keyEquivalent
            item.keyEquivalentModifierMask = eq.modifiers
        }
        return item
    }

    // MARK: - Status Item Click Handling

    @objc private func handleStatusItemClick(_ sender: Any?) {
        guard let event = NSApp.currentEvent else {
            presentContextMenu()
            return
        }
        if event.type == .rightMouseUp || event.modifierFlags.contains(.option) {
            showLibraryPopover()
        } else {
            presentContextMenu()
        }
    }

    private func presentContextMenu() {
        popover?.performClose(nil)
        refreshMenu()
        guard let statusItem else { return }
        statusItem.menu = currentMenu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    // MARK: - Menu Actions

    @objc private func captureFullscreen() { coordinator?.triggerCapture(.fullscreen, overridePostActions: nil) }
    @objc private func captureArea() { coordinator?.triggerCapture(.area, overridePostActions: nil) }
    @objc private func repeatArea() { coordinator?.triggerCapture(.repeatArea, overridePostActions: nil) }
    @objc private func captureActiveWindow() { coordinator?.triggerCapture(.activeWindow, overridePostActions: nil) }
    @objc private func captureScrollingDown() { coordinator?.triggerCapture(.scrollingDown, overridePostActions: nil) }
    @objc private func captureScrollingUp() { coordinator?.triggerCapture(.scrollingUp, overridePostActions: nil) }
    @objc private func captureScrollingRight() { coordinator?.triggerCapture(.scrollingRight, overridePostActions: nil) }
    @objc private func recordWindowMP4() { coordinator?.startWindowScreenRecording(format: .mp4) }

    @objc private func recordAreaMP4() { coordinator?.startScreenRecording(format: .mp4, fullscreen: false) }
    @objc private func recordFullscreenMP4() { coordinator?.startScreenRecording(format: .mp4, fullscreen: true) }
    @objc private func recordAreaGIF() { coordinator?.startScreenRecording(format: .gif, fullscreen: false) }
    @objc private func stopRecording() { coordinator?.stopScreenRecording() }
    @objc private func disableAllClickThrough() { coordinator?.disableAllClickThrough() }
    @objc private func unlockRedactionRules() {
        Task { @MainActor [weak self] in
            await self?.coordinator?.unlockRedactionRulesVault()
        }
    }

    @objc private func captureDelayedDefault() {
        let secs = preferencesStore.preferences.defaultDelaySeconds
        coordinator?.triggerCapture(.delayed(seconds: secs, target: .area), overridePostActions: nil)
    }

    @objc private func captureDelayedPreset(_ sender: NSMenuItem) {
        let secs = max(1, sender.tag)
        coordinator?.triggerCapture(.delayed(seconds: secs, target: .area), overridePostActions: nil)
    }

    @objc private func toggleCaptureStack() {
        coordinator?.toggleCaptureStackTransaction()
    }

    @objc private func captureOCR() { coordinator?.performQuickOCR() }
    @objc private func startColorPicker() { coordinator?.startColorPicker() }
    @objc private func startPixelRuler() { coordinator?.startPixelRuler() }
    @objc private func openClipboard() { coordinator?.openFromClipboard() }
    @objc private func openFile() { coordinator?.openImageFile(nil) }
    @objc private func showEditor() { coordinator?.bringEditorToFront() }
    @objc private func restorePrevious() { coordinator?.restorePreviousPic() }
    @objc private func goNext() { coordinator?.goToNextPic() }
    @objc private func showLibrary() { showLibraryPopover() }
    @objc private func showUploads() { coordinator?.showUploadsWindow() }
    @objc private func openPermissions() { coordinator?.showPermissionCheckSheet() }
    @objc private func openPreferences() { coordinator?.showPreferences(tab: nil) }
    @objc private func quitApp() { NSApp.terminate(nil) }
}
