import Foundation

/// Production `jiest://` URL Scheme parser & command dispatcher (SPEC §12.2).
///
/// Supported routes:
/// - `jiest://show`
/// - `jiest://grab/fullscreen`
/// - `jiest://grab/area`
/// - `jiest://grab/repeat`
/// - `jiest://grab/window` (`/window/active`, `/window/any`)
/// - `jiest://grab/scrolling` (`/scrolling/down`, `/scrolling/reverse`, `/scrolling/up`)
/// - `jiest://grab/delayed`, `jiest://grab/delayed=N` (clamped `1...60`)
/// - `jiest://grab/append`
/// - `jiest://ocr`
/// - `jiest://load/clipboard`
/// - `jiest://load/file` (optional `?path=/abs/path.png`)
/// - `jiest://uploads`
/// - `jiest://settings` (optional `?tab=general|capture|recording|editor|saveAndExport|hotkeys|privacy|advanced`)
/// - `jiest://settings/scrolling/manual/enable`
/// - `jiest://settings/scrolling/manual/disable`
///
/// All `/grab/...` routes support `?then=copy,save,edit,pin,thumbnail,upload` action chaining.
/// Execution is gated by `preferences.enableDeeplinks`.
@MainActor
public final class URLCommandRouter: URLCommandRouting {
    public static let scheme = "jiest"
    public static let minDelaySeconds = 1
    public static let maxDelaySeconds = 60

    private let fileManager: FileManager

    public init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    public func parse(url: URL) -> URLCommand? {
        guard url.scheme?.lowercased() == Self.scheme else { return nil }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }

        let host = (components.host ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !host.isEmpty else { return nil }

        let pathParts = components.path
            .split(separator: "/")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }

        // Safely collect query items without trapping on duplicate keys.
        var queryValues: [String: [String]] = [:]
        for item in components.queryItems ?? [] {
            let key = item.name.lowercased()
            if let value = item.value {
                queryValues[key, default: []].append(value)
            }
        }

        let thenActions = parseThenActions(from: queryValues["then"])

        switch host {
        case "show":
            guard pathParts.isEmpty else { return nil }
            return .show

        case "grab":
            return parseGrabRoute(pathParts: pathParts, queryValues: queryValues, thenActions: thenActions)

        case "ocr":
            guard pathParts.isEmpty else { return nil }
            return .ocr

        case "load":
            return parseLoadRoute(pathParts: pathParts, queryValues: queryValues)

        case "uploads":
            guard pathParts.isEmpty else { return nil }
            return .uploads

        case "settings":
            return parseSettingsRoute(pathParts: pathParts, queryValues: queryValues)

        case "library":
            return parseLibraryRoute(pathParts: pathParts, queryValues: queryValues)

        default:
            return nil
        }
    }

    public func handle(url: URL, coordinator: any AppCoordinating) async -> Bool {
        guard coordinator.preferencesStore.preferences.enableDeeplinks else {
            BSLog.system.warning("Blocked URL scheme command while deeplinks are disabled: \(url.absoluteString, privacy: .public)")
            coordinator.uiServices.editorWindows.showHUDNotification(
                title: L10n.tr("hud.url_api_disabled"),
                subtitle: L10n.tr("hud.url_api_disabled_subtitle"),
                systemImage: "lock.shield",
                actionTitle: L10n.tr("hud.open_preferences"),
                onAction: { coordinator.showPreferences(tab: .advanced) }
            )
            return false
        }

        guard let command = parse(url: url) else {
            BSLog.system.warning("Unrecognized jiest:// URL command: \(url.absoluteString, privacy: .public)")
            return false
        }

        BSLog.system.info("Executing URL command: \(String(describing: command), privacy: .public)")

        switch command {
        case .show:
            coordinator.bringEditorToFront()

        case .grabFullscreen(let then):
            coordinator.triggerCapture(.fullscreen, overridePostActions: then)

        case .grabArea(let then):
            coordinator.triggerCapture(.area, overridePostActions: then)

        case .grabRepeat(let then):
            coordinator.triggerCapture(.repeatArea, overridePostActions: then)

        case .grabActiveWindow(let then):
            coordinator.triggerCapture(.activeWindow, overridePostActions: then)

        case .grabAnyWindow(let then):
            coordinator.triggerCapture(.anyWindow, overridePostActions: then)

        case .grabScrollingDown(let then):
            coordinator.triggerCapture(.scrollingDown, overridePostActions: then)

        case .grabScrollingUp(let then):
            coordinator.triggerCapture(.scrollingUp, overridePostActions: then)

        case .grabDelayed(let seconds, let then):
            let delay = seconds ?? coordinator.preferencesStore.preferences.defaultDelaySeconds
            let clamped = Self.clampDelay(delay)
            coordinator.triggerCapture(.delayed(seconds: clamped, target: .area), overridePostActions: then)

        case .grabAppend:
            coordinator.appendCaptureToActiveEditor()

        case .ocr:
            coordinator.performQuickOCR()

        case .loadClipboard:
            coordinator.openFromClipboard()

        case .loadFile(let path):
            if let path {
                let expandedPath = (path as NSString).expandingTildeInPath
                var isDir: ObjCBool = false
                let exists = fileManager.fileExists(atPath: expandedPath, isDirectory: &isDir)
                guard exists, !isDir.boolValue, fileManager.isReadableFile(atPath: expandedPath) else {
                    BSLog.system.warning("URL load/file path is missing or unreadable: \(expandedPath, privacy: .public)")
                    coordinator.uiServices.editorWindows.showHUDNotification(
                        title: L10n.tr("hud.file_not_readable"),
                        subtitle: URL(fileURLWithPath: expandedPath).lastPathComponent,
                        systemImage: "exclamationmark.triangle",
                        actionTitle: nil,
                        onAction: nil
                    )
                    return false
                }
                coordinator.openImageFile(URL(fileURLWithPath: expandedPath))
            } else {
                coordinator.openImageFile(nil)
            }

        case .uploads:
            coordinator.showUploadsWindow()

        case .settings(let tab):
            coordinator.showPreferences(tab: tab)

        case .setManualScrolling(let enabled):
            coordinator.preferencesStore.update { $0.manualScrollingMode = enabled }
            if coordinator.preferencesStore.preferences.confirmationStyle != .none {
                coordinator.uiServices.editorWindows.showHUDNotification(
                    title: enabled
                        ? L10n.tr("hud.manual_scrolling_enabled")
                        : L10n.tr("hud.manual_scrolling_disabled"),
                    subtitle: enabled
                        ? L10n.tr("hud.manual_scrolling_enabled_subtitle")
                        : L10n.tr("hud.manual_scrolling_disabled_subtitle"),
                    systemImage: "arrow.up.and.down.text.horizontal",
                    actionTitle: nil,
                    onAction: nil
                )
            }

        case .librarySearch(let query):
            coordinator.showLibraryPopover(initialQuery: query)

        case .libraryOpen(let path):
            let expandedPath = (path as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: expandedPath, isDirectory: &isDir), !isDir.boolValue else {
                return false
            }
            coordinator.openImageFile(URL(fileURLWithPath: expandedPath))

        case .libraryReindex(let incremental):
            Task { @MainActor in
                await coordinator.rebuildLibraryOCRIndex(incremental: incremental, progress: nil)
            }
        }

        return true
    }

    // MARK: - Route Parsing Helpers

    private func parseGrabRoute(
        pathParts: [String],
        queryValues: [String: [String]],
        thenActions: PostCaptureActions?
    ) -> URLCommand? {
        guard let target = pathParts.first else {
            return .grabArea(then: thenActions)
        }

        if target.hasPrefix("delayed=") {
            guard pathParts.count == 1 else { return nil }
            let rawSeconds = String(target.dropFirst("delayed=".count))
            guard let parsed = Int(rawSeconds) else { return nil }
            return .grabDelayed(seconds: Self.clampDelay(parsed), then: thenActions)
        }

        switch target {
        case "fullscreen":
            guard pathParts.count == 1 else { return nil }
            return .grabFullscreen(then: thenActions)

        case "area":
            guard pathParts.count == 1 else { return nil }
            return .grabArea(then: thenActions)

        case "repeat":
            guard pathParts.count == 1 else { return nil }
            return .grabRepeat(then: thenActions)

        case "window":
            if pathParts.count == 1 {
                return .grabActiveWindow(then: thenActions)
            }
            guard pathParts.count == 2 else { return nil }
            switch pathParts[1] {
            case "active":
                return .grabActiveWindow(then: thenActions)
            case "any":
                return .grabAnyWindow(then: thenActions)
            default:
                return nil
            }

        case "scrolling":
            if pathParts.count == 1 {
                return .grabScrollingDown(then: thenActions)
            }
            guard pathParts.count == 2 else { return nil }
            switch pathParts[1] {
            case "down":
                return .grabScrollingDown(then: thenActions)
            case "reverse", "up":
                return .grabScrollingUp(then: thenActions)
            default:
                return nil
            }

        case "delayed":
            guard pathParts.count == 1 else { return nil }
            if let rawSeconds = queryValues["seconds"]?.last {
                guard let parsed = Int(rawSeconds) else { return nil }
                return .grabDelayed(seconds: Self.clampDelay(parsed), then: thenActions)
            }
            return .grabDelayed(seconds: nil, then: thenActions)

        case "append":
            guard pathParts.count == 1 else { return nil }
            return .grabAppend(then: thenActions)

        default:
            return nil
        }
    }

    private func parseLoadRoute(
        pathParts: [String],
        queryValues: [String: [String]]
    ) -> URLCommand? {
        guard pathParts.count == 1 else { return nil }
        switch pathParts[0] {
        case "clipboard":
            return .loadClipboard
        case "file":
            let rawPath = queryValues["path"]?.last?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedPath = (rawPath?.isEmpty == false) ? rawPath : nil
            return .loadFile(path: resolvedPath)
        default:
            return nil
        }
    }

    private func parseSettingsRoute(
        pathParts: [String],
        queryValues: [String: [String]]
    ) -> URLCommand? {
        if pathParts.isEmpty {
            let tab = parsePreferencesTab(queryValues["tab"]?.last)
            return .settings(tab: tab)
        }
        if pathParts == ["scrolling", "manual", "enable"] {
            return .setManualScrolling(enabled: true)
        }
        if pathParts == ["scrolling", "manual", "disable"] {
            return .setManualScrolling(enabled: false)
        }
        return nil
    }

    private func parseLibraryRoute(
        pathParts: [String],
        queryValues: [String: [String]]
    ) -> URLCommand? {
        guard let action = pathParts.first else {
            return .librarySearch(query: queryValues["q"]?.last ?? queryValues["query"]?.last)
        }
        switch action {
        case "search":
            return .librarySearch(query: queryValues["q"]?.last ?? queryValues["query"]?.last)
        case "open":
            guard let path = queryValues["path"]?.last?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !path.isEmpty else { return nil }
            return .libraryOpen(path: path)
        case "reindex":
            let fullFlag = queryValues["full"]?.last?.lowercased()
            let incremental = !(fullFlag == "1" || fullFlag == "true")
            return .libraryReindex(incremental: incremental)
        default:
            return nil
        }
    }

    private func parseThenActions(from values: [String]?) -> PostCaptureActions? {
        guard let values, !values.isEmpty else { return nil }
        let combined = values.joined(separator: ",")
        let parsed = PostCaptureActions.parse(queryValue: combined)
        return parsed.isEmpty ? nil : parsed
    }

    private func parsePreferencesTab(_ raw: String?) -> PreferencesTab? {
        guard let raw else { return nil }
        if let direct = PreferencesTab(rawValue: raw) {
            return direct
        }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "general": return .general
        case "save", "export", "saveandexport", "save-and-export", "save_and_export": return .saveAndExport
        case "hotkeys", "shortcuts": return .hotkeys
        case "advanced": return .advanced
        default: return nil
        }
    }

    private static func clampDelay(_ seconds: Int) -> Int {
        max(minDelaySeconds, min(maxDelaySeconds, seconds))
    }
}
