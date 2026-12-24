import AppKit

/// Action target for application-level menu items installed by `AppMainMenuBuilder`.
/// Retained statically so `NSApp.mainMenu` never holds a dangling target after an
/// `EditorWindowController` or `PreferencesWindowController` closes.
@MainActor
final class AppMenuActionProxy: NSObject, NSMenuItemValidation {
    weak var coordinator: (any AppCoordinating)?

    @objc func openSettings(_ sender: Any?) {
        coordinator?.showPreferences(tab: nil)
    }

    @objc func showEditor(_ sender: Any?) {
        coordinator?.bringEditorToFront()
    }

    @objc func showLibrary(_ sender: Any?) {
        coordinator?.showLibraryPopover()
    }

    @objc func showUploads(_ sender: Any?) {
        coordinator?.showUploadsWindow()
    }

    @objc func showPermissions(_ sender: Any?) {
        coordinator?.showPermissionCheckSheet()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(openSettings(_:)),
             #selector(showEditor(_:)),
             #selector(showLibrary(_:)),
             #selector(showUploads(_:)),
             #selector(showPermissions(_:)):
            return coordinator != nil
        default:
            return true
        }
    }
}

/// Builds and installs the always-valid app-level macOS system menu bar for Jiest.
@MainActor
enum AppMainMenuBuilder {
    private static let actionProxy = AppMenuActionProxy()
    private static weak var installedMainMenu: NSMenu?

    static var isDefaultMenuInstalled: Bool {
        guard let installedMainMenu else { return false }
        return NSApp.mainMenu === installedMainMenu
    }

    static func installDefaultMainMenu(coordinator: (any AppCoordinating)?) {
        actionProxy.coordinator = coordinator
        let components = buildMenuComponents()
        installedMainMenu = components.mainMenu
        NSApp.mainMenu = components.mainMenu
        NSApp.windowsMenu = components.windowMenu
    }

    static func buildMainMenu(coordinator: (any AppCoordinating)? = nil) -> NSMenu {
        if let coordinator {
            actionProxy.coordinator = coordinator
        }
        return buildMenuComponents().mainMenu
    }

    // MARK: - Private Builders

    private static func buildMenuComponents() -> (mainMenu: NSMenu, windowMenu: NSMenu) {
        let mainMenu = NSMenu(title: "MainMenu")

        let appTitle = L10n.tr("app.name")
        let appItem = NSMenuItem(title: appTitle, action: nil, keyEquivalent: "")
        appItem.submenu = buildAppMenu(title: appTitle)
        mainMenu.addItem(appItem)

        let editTitle = L10n.tr("main_menu.edit")
        let editItem = NSMenuItem(title: editTitle, action: nil, keyEquivalent: "")
        editItem.submenu = buildEditMenu(title: editTitle)
        mainMenu.addItem(editItem)

        let windowTitle = L10n.tr("main_menu.window")
        let windowMenu = buildWindowMenu(title: windowTitle)
        let windowItem = NSMenuItem(title: windowTitle, action: nil, keyEquivalent: "")
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)

        return (mainMenu, windowMenu)
    }

    private static func buildAppMenu(title: String) -> NSMenu {
        let menu = NSMenu(title: title)

        menu.addItem(
            makeItem(
                title: L10n.tr("main_menu.app.about"),
                action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                target: nil
            )
        )
        menu.addItem(.separator())

        menu.addItem(
            makeItem(
                title: L10n.tr("main_menu.app.preferences"),
                action: #selector(AppMenuActionProxy.openSettings(_:)),
                keyEquivalent: ",",
                modifiers: [.command],
                target: actionProxy
            )
        )
        menu.addItem(.separator())

        menu.addItem(
            makeItem(
                title: L10n.tr("main_menu.window.show_editor"),
                action: #selector(AppMenuActionProxy.showEditor(_:)),
                target: actionProxy
            )
        )
        menu.addItem(
            makeItem(
                title: L10n.tr("main_menu.window.library"),
                action: #selector(AppMenuActionProxy.showLibrary(_:)),
                target: actionProxy
            )
        )
        menu.addItem(.separator())

        menu.addItem(
            makeItem(
                title: L10n.tr("main_menu.app.hide"),
                action: #selector(NSApplication.hide(_:)),
                keyEquivalent: "h",
                modifiers: [.command],
                target: nil
            )
        )
        menu.addItem(
            makeItem(
                title: L10n.tr("main_menu.app.hide_others"),
                action: #selector(NSApplication.hideOtherApplications(_:)),
                keyEquivalent: "h",
                modifiers: [.command, .option],
                target: nil
            )
        )
        menu.addItem(
            makeItem(
                title: L10n.tr("main_menu.app.show_all"),
                action: #selector(NSApplication.unhideAllApplications(_:)),
                target: nil
            )
        )
        menu.addItem(.separator())

        menu.addItem(
            makeItem(
                title: L10n.tr("main_menu.app.quit"),
                action: #selector(NSApplication.terminate(_:)),
                keyEquivalent: "q",
                modifiers: [.command],
                target: nil
            )
        )

        return menu
    }

    private static func buildEditMenu(title: String) -> NSMenu {
        let menu = NSMenu(title: title)

        menu.addItem(
            makeItem(
                title: L10n.tr("main_menu.edit.undo"),
                action: Selector(("undo:")),
                keyEquivalent: "z",
                modifiers: [.command],
                target: nil
            )
        )
        menu.addItem(
            makeItem(
                title: L10n.tr("main_menu.edit.redo"),
                action: Selector(("redo:")),
                keyEquivalent: "z",
                modifiers: [.command, .shift],
                target: nil
            )
        )
        menu.addItem(.separator())

        menu.addItem(
            makeItem(
                title: L10n.tr("main_menu.edit.cut"),
                action: #selector(NSText.cut(_:)),
                keyEquivalent: "x",
                modifiers: [.command],
                target: nil
            )
        )
        menu.addItem(
            makeItem(
                title: L10n.tr("main_menu.edit.copy"),
                action: #selector(NSText.copy(_:)),
                keyEquivalent: "c",
                modifiers: [.command],
                target: nil
            )
        )
        menu.addItem(
            makeItem(
                title: L10n.tr("main_menu.edit.paste"),
                action: #selector(NSText.paste(_:)),
                keyEquivalent: "v",
                modifiers: [.command],
                target: nil
            )
        )
        menu.addItem(
            makeItem(
                title: L10n.tr("main_menu.edit.paste_match_style"),
                action: #selector(NSTextView.pasteAsPlainText(_:)),
                keyEquivalent: "v",
                modifiers: [.command, .option, .shift],
                target: nil
            )
        )
        menu.addItem(
            makeItem(
                title: L10n.tr("main_menu.edit.delete"),
                action: #selector(NSText.delete(_:)),
                target: nil
            )
        )
        menu.addItem(
            makeItem(
                title: L10n.tr("main_menu.edit.select_all"),
                action: #selector(NSText.selectAll(_:)),
                keyEquivalent: "a",
                modifiers: [.command],
                target: nil
            )
        )

        return menu
    }

    private static func buildWindowMenu(title: String) -> NSMenu {
        let menu = NSMenu(title: title)

        menu.addItem(
            makeItem(
                title: L10n.tr("main_menu.file.close"),
                action: #selector(NSWindow.performClose(_:)),
                keyEquivalent: "w",
                modifiers: [.command],
                target: nil
            )
        )
        menu.addItem(
            makeItem(
                title: L10n.tr("main_menu.window.minimize"),
                action: #selector(NSWindow.performMiniaturize(_:)),
                keyEquivalent: "m",
                modifiers: [.command],
                target: nil
            )
        )
        menu.addItem(
            makeItem(
                title: L10n.tr("main_menu.window.zoom"),
                action: #selector(NSWindow.performZoom(_:)),
                target: nil
            )
        )
        menu.addItem(.separator())

        menu.addItem(
            makeItem(
                title: L10n.tr("main_menu.window.show_editor"),
                action: #selector(AppMenuActionProxy.showEditor(_:)),
                target: actionProxy
            )
        )
        menu.addItem(
            makeItem(
                title: L10n.tr("main_menu.app.preferences"),
                action: #selector(AppMenuActionProxy.openSettings(_:)),
                target: actionProxy
            )
        )
        menu.addItem(
            makeItem(
                title: L10n.tr("main_menu.window.library"),
                action: #selector(AppMenuActionProxy.showLibrary(_:)),
                target: actionProxy
            )
        )
        menu.addItem(
            makeItem(
                title: L10n.tr("main_menu.window.uploads"),
                action: #selector(AppMenuActionProxy.showUploads(_:)),
                target: actionProxy
            )
        )
        menu.addItem(
            makeItem(
                title: L10n.tr("main_menu.window.permissions"),
                action: #selector(AppMenuActionProxy.showPermissions(_:)),
                target: actionProxy
            )
        )
        menu.addItem(.separator())

        menu.addItem(
            makeItem(
                title: L10n.tr("main_menu.window.bring_all_to_front"),
                action: #selector(NSApplication.arrangeInFront(_:)),
                target: nil
            )
        )

        return menu
    }

    private static func makeItem(
        title: String,
        action: Selector,
        keyEquivalent: String = "",
        modifiers: NSEvent.ModifierFlags = [],
        target: AnyObject?
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
        item.keyEquivalentModifierMask = keyEquivalent.isEmpty ? [] : modifiers
        item.target = target
        return item
    }
}
