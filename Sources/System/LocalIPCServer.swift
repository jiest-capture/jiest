import Foundation

/// Local IPC listener over `DistributedNotificationCenter` allowing shell scripts, Raycast,
/// or a companion CLI (`jiest-cli`) to dispatch structured commands into the running Jiest app (M3-7).
@MainActor
public final class LocalIPCServer {
    public static let commandNotificationName = Notification.Name("com.jiest.ipc.command")

    private weak var coordinator: (any AppCoordinating)?
    private var observer: NSObjectProtocol?

    public init() {}

    public func start(coordinator: any AppCoordinating) {
        self.coordinator = coordinator
        stop()

        observer = DistributedNotificationCenter.default().addObserver(
            forName: Self.commandNotificationName,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let commandString = notification.object as? String
            Task { @MainActor [weak self] in
                guard let self, let commandString else { return }
                self.handleCommand(commandString)
            }
        }
    }

    public func stop() {
        if let observer {
            DistributedNotificationCenter.default().removeObserver(observer)
            self.observer = nil
        }
    }

    /// Dispatches either a `jiest://` deeplink or a shorthand CLI verb (`area`, `fullscreen`, `ocr`, `stack`, `clipboard`, `library`, `reindex`).
    public func handleCommand(_ rawCommand: String) {
        guard let coordinator else { return }
        let trimmed = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if trimmed.lowercased().hasPrefix("jiest://"), let url = URL(string: trimmed) {
            coordinator.handleIncomingURL(url)
            return
        }

        let lower = trimmed.lowercased()
        if lower == "library" || lower == "search" {
            coordinator.showLibraryPopover()
            return
        }
        if lower.hasPrefix("open ") {
            let path = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !path.isEmpty {
                coordinator.openImageFile(URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
            }
            return
        }
        if lower == "reindex" || lower == "reindex-full" {
            let incremental = (lower == "reindex")
            Task { @MainActor in
                await coordinator.rebuildLibraryOCRIndex(incremental: incremental, progress: nil)
            }
            return
        }

        switch lower {
        case "area":
            coordinator.triggerCapture(.area, overridePostActions: nil)
        case "fullscreen":
            coordinator.triggerCapture(.fullscreen, overridePostActions: nil)
        case "window":
            coordinator.triggerCapture(.activeWindow, overridePostActions: nil)
        case "ocr":
            coordinator.performQuickOCR()
        case "clipboard":
            coordinator.openFromClipboard()
        case "stack", "stack-toggle":
            coordinator.toggleCaptureStackTransaction()
        case "disable-ghost":
            coordinator.uiServices.pinnedWindows.disableAllClickThrough()
        default:
            BSLog.system.warning("Ignored unknown local IPC command: \(trimmed, privacy: .public)")
        }
    }
}
