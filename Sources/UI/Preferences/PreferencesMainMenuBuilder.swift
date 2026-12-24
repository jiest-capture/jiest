import AppKit

/// Builds and installs an independent macOS system menu bar for the standalone Preferences window.
@MainActor
enum PreferencesMainMenuBuilder {
    static func buildMainMenu(target: PreferencesWindowController) -> NSMenu {
        buildMenuComponents(target: target).mainMenu
    }

    static func installMainMenu(target: PreferencesWindowController) {
        let components = buildMenuComponents(target: target)
        NSApp.mainMenu = components.mainMenu
        NSApp.windowsMenu = components.windowMenu
    }

    // MARK: - Private Builders

    private static func buildMenuComponents(
        target: PreferencesWindowController
    ) -> (mainMenu: NSMenu, windowMenu: NSMenu) {
        let mainMenu = NSMenu(title: "MainMenu")

        let appTitle = L10n.tr("app.name")
        let appItem = NSMenuItem(title: appTitle, action: nil, keyEquivalent: "")
        appItem.submenu = buildAppMenu(title: appTitle, target: target)
        mainMenu.addItem(appItem)

        let editTitle = L10n.tr("main_menu.edit")
        let editItem = NSMenuItem(title: editTitle, action: nil, keyEquivalent: "")
        editItem.submenu = buildEditMenu(title: editTitle)
        mainMenu.addItem(editItem)

        let viewTitle = L10n.tr("main_menu.view")
        let viewItem = NSMenuItem(title: viewTitle, action: nil, keyEquivalent: "")
        viewItem.submenu = buildViewMenu(title: viewTitle, target: target)
        mainMenu.addItem(viewItem)

        let windowTitle = L10n.tr("main_menu.window")
        let windowMenu = buildWindowMenu(title: windowTitle, target: target)
        let windowItem = NSMenuItem(title: windowTitle, action: nil, keyEquivalent: "")
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)

        return (mainMenu, windowMenu)
    }

    private static func buildAppMenu(title: String, target: PreferencesWindowController) -> NSMenu {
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
                action: #selector(PreferencesWindowController.menuOpenPreferences(_:)),
                keyEquivalent: ",",
                modifiers: [.command],
                target: target
            )
        )
        menu.addItem(
            makeItem(
                title: L10n.tr("main_menu.window.show_editor"),
                action: #selector(PreferencesWindowController.menuShowEditor(_:)),
                target: target
            )
        )
        menu.addItem(
            makeItem(
                title: L10n.tr("main_menu.window.library"),
                action: #selector(PreferencesWindowController.menuShowLibrary(_:)),
                target: target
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

    private static func buildViewMenu(title: String, target: PreferencesWindowController) -> NSMenu {
        let menu = NSMenu(title: title)

        for (index, tab) in PreferencesTab.allCases.enumerated() {
            let keyEquivalent = index < 9 ? "\(index + 1)" : ""
            let item = makeItem(
                title: tab.displayName,
                action: #selector(PreferencesWindowController.menuSelectTab(_:)),
                keyEquivalent: keyEquivalent,
                modifiers: keyEquivalent.isEmpty ? [] : [.command],
                target: target
            )
            item.representedObject = tab.rawValue
            menu.addItem(item)
        }

        return menu
    }

    private static func buildWindowMenu(title: String, target: PreferencesWindowController) -> NSMenu {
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
                action: #selector(PreferencesWindowController.menuShowEditor(_:)),
                target: target
            )
        )
        menu.addItem(
            makeItem(
                title: L10n.tr("main_menu.app.preferences"),
                action: #selector(PreferencesWindowController.menuOpenPreferences(_:)),
                target: target
            )
        )
        menu.addItem(
            makeItem(
                title: L10n.tr("main_menu.window.library"),
                action: #selector(PreferencesWindowController.menuShowLibrary(_:)),
                target: target
            )
        )
        menu.addItem(
            makeItem(
                title: L10n.tr("main_menu.window.uploads"),
                action: #selector(PreferencesWindowController.menuShowUploads(_:)),
                target: target
            )
        )
        menu.addItem(
            makeItem(
                title: L10n.tr("main_menu.window.permissions"),
                action: #selector(PreferencesWindowController.menuShowPermissions(_:)),
                target: target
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
